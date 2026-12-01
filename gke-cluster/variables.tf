variable "project_id"      { type = string }
variable "host_project_id" { type = string }
variable "cluster_name"    { type = string }
variable "zone"            { type = string }
variable "nodes_subnet"    { type = string }
variable "master_cidr"     { type = string }
variable "node_count"      { type = number }
variable "machine_type"    { type = string }
variable "spot"            { type = bool }
variable "environment"     { type = string }
variable "node_sa_email"   { type = string }
variable "network" {
  type    = string
  default = "shared-vpc"
}
