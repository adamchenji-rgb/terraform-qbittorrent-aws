variable "aws_region" {
  description = "The AWS region to use"
  default     = "ap-east-1"
}


variable "shared_credentials_file" {
  description = "The location of the AWS shared credentials file (e.g. ~dominic/.aws/credentials)"
}


variable "instance_type" {
  description = "The instance type to use"
  default     = "t3.medium"
}

variable "instance_root_block_device_volume_size" {
  description = "The size of the root block device volume of the EC2 instance in GiB"
  default     = 50
}


