# Child module: the caller's root configuration supplies the aws provider (the lakehouse's account and region) and
# the state backend. See README.
terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source = "hashicorp/aws"
      # 6.69.0 fails to upload a local zip ("bufio.Scanner: token too long", hashicorp/terraform-provider-aws#50474),
      # fixed in 6.69.1.
      version = ">= 6.44.0, != 6.69.0"
    }
  }
}
