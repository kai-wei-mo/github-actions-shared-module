resource "null_resource" "dogfood" {
  triggers = {
    purpose    = "dogfood terraform-format"
    name       = "example"
    longername = "example"
  }
}

output "purpose" {
  value = null_resource.dogfood.triggers.purpose
}
