# Boundary Enterprise Reproduction for AWS
## Abstract
Terraform reproduction that provisions x number of controllers, an ingress worker, postgress backend, and x number of optional intermediate/egress workers for multi-hop POC.  Postgress backend is on ec2 instead of RDS for ease of setup. Created for my support engineer colleagues.

## Prerequisites
- Terraform installed
- authentication to AWS CLI configured (via doormat for Hashi)
- pre-existing VPC ID of your default region

## Procedure
### Setup
- clone repo and cd into it
- add boundary license and AWS VPC ID into `terraform.tfvars`
- set desired boundary version in `terraform.tfvars`, or set to "" for latest
- run `terraform plan`
- if no errors, run `terraform apply`
- after some time, tf output should show the following resources created:
  - controller
  - ingres worker
  - postgres db
  - test target
  - private key that all instances have been configured to accept
- tf output will also provide ssh commands for each instance
- can always run `terraform output` to reproduce output at anytime
### Testing features
- ssh into controller using ssh command from terraform output
- aliases have been pre-saved into `~/.bashrc`
- run alias `initlogs` to view pre-existing boundary resources that were created at startup
- run alias `adminauth` to authenticate to boundary CLI
- test you are authenticated by listing workers: `boundary workers list` (should see `ingress-worker-1`)
- admin password has also been saved for ease of authentication to admin consul/client desktop: `echo $B_PASS`
### Connecting to Admin Console
- terraform output will have URL under `controller_api_urls`; enter it into the browser
- login with username `admin` and password pre-saved to `B_PASS` env var on the controller   
### Connecting to Target
- private ssh key has been pre-saved to ec2-user's home directory for configuring Boundary connectivity to test target
- target public IP has also been pre-saved as evironment variable `TARGET_IP`
- create [credential store](https://developer.hashicorp.com/boundary/docs/commands/credential-stores/create) and ssh [credentials](https://developer.hashicorp.com/boundary/docs/commands/credentials/create#command-options) for it:
```
# save project id in env var
export B_PROJ_ID=$(boundary scopes list -recursive -format=json | jq -r '.items[] | select(.type == "project") | .id')

# create static credential store for ssh in project scope (targets can only exist in project scope)
export B_CRED_STORE_ID=$(boundary credential-stores create static -scope-id $B_PROJ_ID -name ec2-cred-stor -format json | jq -r '.item.id')

# create creds (and save created ID) for credential store using pre-saved ssh key and credential store ID from above
export B_CRED_ID=$(boundary credentials create ssh-private-key \
   -credential-store-id $B_CRED_STORE_ID \
   -username ec2-user \
   -private-key file://boundary-enterprise-key.pem \
   -format json | jq -r '.item.id')
```
- [update](https://developer.hashicorp.com/boundary/docs/commands/targets/update#usages-by-type) pre-created tcp target's ip and [attach credential store](https://developer.hashicorp.com/boundary/docs/commands/targets/add-credential-sources)
```
# get target ID (using target configured for direct address)
export B_T_ID=$(boundary targets list -recursive -format json | jq -r '.items[] | select(.name == "Generated target with a direct address") | .id')

# update target with ip of ssh target ec2 instance
boundary targets update tcp -id $B_T_ID -address=$TARGET_IP

# add credential store from above to target
boundary targets set-credential-sources -id $B_T_ID -brokered-credential-source $B_CRED_ID
```
- finally, [connect](https://developer.hashicorp.com/boundary/docs/commands/connect/ssh) to ssh target:
```
# invoke ssh client for target
boundary connect ssh -target-id $B_T_ID
```
  
  
