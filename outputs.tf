output "ec2_instance_dns" {
  value = aws_eip.plain_eip.public_dns
}

output "ec2_instance_ip" {
  value = aws_eip.plain_eip.public_ip
}


output "connection_string" {
  value = "ssh -i ${module.key_pair.key_pair_name}.pem ubuntu@${aws_eip.plain_eip.public_ip}"
}

output "private_key_file" {
  value = "${module.key_pair.key_pair_name}.pem"
}

