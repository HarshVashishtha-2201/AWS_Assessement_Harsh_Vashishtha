# High Availability + Auto Scaling — Terraform

This repo contains a single-file Terraform example to deploy a Highly-Available architecture on AWS:
- Internet-facing Application Load Balancer (ALB)
- Private EC2 instances in private subnets
- Auto Scaling Group (ASG) across two AZs
- ALB -> Target Group -> ASG (routing public -> ALB -> private instances)

---

# File: README.md

## What this deploys
1. VPC with 2 public and 2 private subnets (spanning 2 AZs)
2. Internet Gateway + Public route table
3. NAT Gateway for private subnet egress (1 NAT GW in a public subnet)
4. Security Groups: ALB SG (allows 80/443 from anywhere), Instance SG (allows 80 from ALB SG)
5. Application Load Balancer (internet-facing)
6. Target Group for HTTP (port 80)
7. Launch Template for EC2 (Amazon Linux 2, simple user_data web server)
8. Auto Scaling Group attached to the Target Group with desired/min/max capacity

## How traffic flows
Public client → Internet → ALB (public subnets) → ALB Listener forwards to Target Group → ASG-launched EC2 instances (private subnets)

## Quick usage
1. `terraform init`
2. `terraform plan -var 'key_name=your-key' -var 'allowed_ssh_cidr=YOUR_IP/32'`
3. `terraform apply -var 'key_name=your-key' -var 'allowed_ssh_cidr=YOUR_IP/32' -auto-approve`
4. Visit the ALB DNS name output by Terraform (see outputs)

NOTE: Replace variables with your values (key pair name, region, AMI if needed).

---

# File: variables.tf

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

variable "public_subnets" {
  type    = list(string)
  default = ["10.0.1.0/24", "10.0.2.0/24"]
}

variable "private_subnets" {
  type    = list(string)
  default = ["10.0.11.0/24", "10.0.12.0/24"]
}

variable "azs" {
  type    = list(string)
  default = ["${var.region}a", "${var.region}b"]
}

variable "instance_type" {
  type    = string
  default = "t3.micro"
}

variable "key_name" {
  type = string
}

variable "allowed_ssh_cidr" {
  type = string
  default = "0.0.0.0/0"
}

variable "desired_capacity" {
  type    = number
  default = 2
}

variable "min_size" {
  type    = number
  default = 2
}

variable "max_size" {
  type    = number
  default = 4
}

# File: provider.tf

terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 4.0"
    }
  }
  required_version = ">= 1.2.0"
}

provider "aws" {
  region = var.region
}

# File: main.tf

resource "aws_vpc" "main" {
  cidr_block = var.vpc_cidr
  tags = { Name = "ha-asg-vpc" }
}

# Public subnets
resource "aws_subnet" "public" {
  count                   = length(var.public_subnets)
  vpc_id                  = aws_vpc.main.id
  cidr_block              = var.public_subnets[count.index]
  availability_zone       = var.azs[count.index]
  map_public_ip_on_launch = true
  tags = { Name = "public-${count.index + 1}" }
}

# Private subnets
resource "aws_subnet" "private" {
  count             = length(var.private_subnets)
  vpc_id            = aws_vpc.main.id
  cidr_block        = var.private_subnets[count.index]
  availability_zone = var.azs[count.index]
  tags = { Name = "private-${count.index + 1}" }
}

# Internet Gateway and public route table
resource "aws_internet_gateway" "igw" {
  vpc_id = aws_vpc.main.id
  tags = { Name = "ha-igw" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.igw.id
  }
  tags = { Name = "public-rt" }
}

resource "aws_route_table_association" "public_assoc" {
  count          = length(aws_subnet.public)
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# Elastic IP for NAT
resource "aws_eip" "nat_eip" {
  vpc = true
}

# NAT Gateway (placed in first public subnet)
resource "aws_nat_gateway" "nat" {
  allocation_id = aws_eip.nat_eip.id
  subnet_id     = aws_subnet.public[0].id
  depends_on    = [aws_internet_gateway.igw]
  tags = { Name = "ha-nat" }
}

# Private route table
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.main.id
  route {
    cidr_block     = "0.0.0.0/0"
    nat_gateway_id = aws_nat_gateway.nat.id
  }
  tags = { Name = "private-rt" }
}

resource "aws_route_table_association" "private_assoc" {
  count          = length(aws_subnet.private)
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}

# Security Groups
# ALB SG: allow HTTP/HTTPS from anywhere
resource "aws_security_group" "alb_sg" {
  name        = "alb-sg"
  description = "Allow HTTP/HTTPS from internet"
  vpc_id      = aws_vpc.main.id
  ingress {
    description      = "HTTP"
    from_port        = 80
    to_port          = 80
    protocol         = "tcp"
    cidr_blocks      = ["0.0.0.0/0"]
  }
  ingress {
    description      = "HTTPS"
    from_port        = 443
    to_port          = 443
    protocol         = "tcp"
    cidr_blocks      = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
  tags = { Name = "alb-sg" }
}

# Instance SG: allow inbound 80 only from ALB SG; allow SSH from your IP if provided
resource "aws_security_group" "instance_sg" {
  name        = "instance-sg"
  description = "Allow traffic only from ALB and SSH from allowed IP"
  vpc_id      = aws_vpc.main.id

  ingress {
    from_port       = 80
    to_port         = 80
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
    description     = "Allow HTTP from ALB"
  }

  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.allowed_ssh_cidr]
    description = "SSH from your IP"
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "instance-sg" }
}

# ALB
resource "aws_lb" "app_alb" {
  name               = "ha-app-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = aws_subnet.public[*].id
  tags = { Name = "ha-alb" }
}

# Target Group
resource "aws_lb_target_group" "app_tg" {
  name     = "ha-app-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.main.id
  health_check {
    path                = "/"
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
  tags = { Name = "ha-tg" }
}

# Listener
resource "aws_lb_listener" "http"" {
  load_balancer_arn = aws_lb.app_alb.arn
  port              = "80"
  protocol          = "HTTP"
  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app_tg.arn
  }
}

# IAM role for instance (if needed - optional). We'll skip complex IAM for simplicity.

# Launch Template (user_data installs a simple web server)
data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]
  filter { name = "name"  , values = ["amzn2-ami-hvm-*-x86_64-gp2"] }
}

resource "aws_launch_template" "web_lt" {
  name_prefix   = "ha-web-lt-"
  image_id      = data.aws_ami.amazon_linux.id
  instance_type = var.instance_type
  key_name      = var.key_name

  network_interfaces {
    security_groups = [aws_security_group.instance_sg.id]
    associate_public_ip_address = false
  }

  user_data = base64encode(<<-EOF
                #!/bin/bash
                yum update -y
                yum install -y httpd
                systemctl enable httpd
                systemctl start httpd
                echo "<html><body><h1>ASG web server from \$(hostname)</h1></body></html>" > /var/www/html/index.html
                EOF
  )

  tag_specifications {
    resource_type = "instance"
    tags = { Name = "ha-asg-instance" }
  }
}

# Auto Scaling Group
resource "aws_autoscaling_group" "app_asg" {
  name                      = "ha-app-asg"
  max_size                  = var.max_size
  min_size                  = var.min_size
  desired_capacity          = var.desired_capacity
  vpc_zone_identifier       = aws_subnet.private[*].id
  launch_template {
    id      = aws_launch_template.web_lt.id
    version = "$Latest"
  }

  target_group_arns = [aws_lb_target_group.app_tg.arn]

  health_check_type         = "ELB"
  health_check_grace_period = 30

  tag {
    key                 = "Name"
    value               = "ha-asg-instance"
    propagate_at_launch = true
  }

  lifecycle {
    create_before_destroy = true
  }
}

# Outputs
output "alb_dns" {
  value = aws_lb.app_alb.dns_name
}

output "asg_name" {
  value = aws_autoscaling_group.app_asg.name
}

output "target_group_arn" {
  value = aws_lb_target_group.app_tg.arn
}

# End of file
