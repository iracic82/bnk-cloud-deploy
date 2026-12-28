output "cluster_name" { value = module.eks.cluster_name }
output "region" { value = local.aws.region }
output "facts_parameter" { value = aws_ssm_parameter.facts.name }
output "kubeconfig_command" {
  value = "aws eks update-kubeconfig --region ${local.aws.region} --name ${module.eks.cluster_name}"
}
