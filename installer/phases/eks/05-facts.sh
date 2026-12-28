# shellcheck shell=bash
# Platform facts from Terraform (SSM parameter): VPC, subnets, ENIs, service CIDR, roles
export AWS_REGION; AWS_REGION="$(cl .aws.region)"
FACTS="$(aws ssm get-parameter --region "$AWS_REGION" --name "/bnk-cloud-deploy/$CLUSTER/facts" --query Parameter.Value --output text)" \
  || die "facts parameter missing: has terraform applied platforms/eks/terraform for $CLUSTER?"
export FACTS VPC_ID VPC_CIDR SERVICE_CIDR AZ MGMT_SUBNET MGMT_CIDR EXT_SUBNET EXT_CIDR EXT_PREFIX EXT_ENI EXT_MAC
VPC_ID="$(fact .vpc_id)"; VPC_CIDR="$(fact .vpc_cidr)"; SERVICE_CIDR="$(fact .service_cidr)"; AZ="$(fact .az)"
MGMT_SUBNET="$(fact .subnets.mgmt.id)"; MGMT_CIDR="$(fact .subnets.mgmt.cidr)"
EXT_SUBNET="$(fact .subnets.ext.id)"; EXT_CIDR="$(fact .subnets.ext.cidr)"; EXT_PREFIX="${EXT_CIDR%.*/*}"
EXT_ENI="$(fact .enis.ext.id)"; EXT_MAC="$(fact .enis.ext.mac)"
[[ "${EXT_CIDR#*/}" == "24" ]] || die "TMM external subnet must be a /24 (got $EXT_CIDR)"
# sizing knobs, cluster file overrides the awsbnkctl-proven defaults
export TMM_CPU TMM_MEMORY TMM_HUGEPAGES PAL_CPU_SET TMM_MTU DEPLOYMENT_SIZE STORAGE_CLASS CA_ISSUER
TMM_CPU="$(cl '.bnk_tmm.cpu // "2"')"; TMM_MEMORY="$(cl '.bnk_tmm.memory // "8Gi"')"
TMM_HUGEPAGES="$(cl '.bnk_tmm.hugepages // "4Gi"')"; PAL_CPU_SET="$(cl '.bnk_tmm.pal_cpu_set // "0,2"')"
TMM_MTU="$(cl '.bnk_tmm.mtu // "9000"')"; DEPLOYMENT_SIZE="$(cl '.bnk_tmm.deployment_size // "Small"')"
STORAGE_CLASS=bnk-gp3; CA_ISSUER="$CLUSTER-ca-cluster-issuer"
ok "facts: VPC $VPC_ID ($VPC_CIDR), services $SERVICE_CIDR, TMM ext $EXT_CIDR on $EXT_ENI in $AZ"
