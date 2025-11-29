variable "aws_region" {
  description = "The AWS region to use"
  default     = "ap-east-1"
}
variable "namespace" {
  description = "Top level namespace of the project"
}

variable "shared_credentials_file" {
  description = "The location of the AWS shared credentials file (e.g. ~dominic/.aws/credentials)"
}


variable "instance_type" {
  description = "The instance type to use"
  default     = "t3.micro"
}

variable "instance_root_block_device_volume_size" {
  description = "The size of the root block device volume of the EC2 instance in GiB"
  default     = 8
}

variable "ec2_username" {
  description = "The user to connect to the EC2 as"
  default     = "ec2-user"
}


