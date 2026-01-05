

data "aws_ami" "ubuntu" {
  most_recent = true

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-focal-20.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }

  owners = ["099720109477"]
}



module "key_pair" {
  source = "terraform-aws-modules/key-pair/aws"

  key_name           = "torrent-key"
  create_private_key = true
}

resource "local_sensitive_file" "private_key" {
  content         = module.key_pair.private_key_pem
  filename        = "${module.key_pair.key_pair_name}.pem"
  file_permission = "0400"
}

resource "aws_instance" "plain" {
  ami                         = data.aws_ami.ubuntu.id
  associate_public_ip_address = true
  instance_type               = var.instance_type
  key_name                    = module.key_pair.key_pair_name

  vpc_security_group_ids = [
    aws_security_group.plain.id,
  ]

  root_block_device {
    volume_type           = "gp2"
    volume_size           = var.instance_root_block_device_volume_size
    delete_on_termination = true
  }


  tags = {
    Name = "torrent-instance"
  }
}

resource "aws_eip" "plain_eip" {
  instance = aws_instance.plain.id
}

resource "aws_security_group" "plain" {
  name = "torrent-security-group"
  lifecycle {
    create_before_destroy = true
  }
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = -1
    cidr_blocks = ["0.0.0.0/0"]
  }
}


resource "null_resource" "provision" {
  provisioner "remote-exec" {
    connection {
      host        = aws_eip.plain_eip.public_ip
      user        = "ubuntu"
      private_key = file("${module.key_pair.key_pair_name}.pem")
    }
    inline = ["echo 'connected!'"]
  }
  provisioner "local-exec" {
    command = "ansible-playbook --private-key ${module.key_pair.key_pair_name}.pem -i '${aws_eip.plain_eip.public_ip},' ./master.yaml"
  }
}
# yt-dlp --convert-thumbnails "jpg" --format "bv[ext=mp4]+ba[ext=m4a]" --write-auto-subs --sub-langs "zh-Hans,en" --write-thumbnail --embed-metadata --merge-output-format "mp4" --convert-subs srt --output "%(title)s.mp4" https://www.youtube.com/watch?v=gWFlpCBMyIk&t=990s&ab_channel=TylerOliveira

