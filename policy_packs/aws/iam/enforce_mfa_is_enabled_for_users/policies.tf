# AWS > IAM > User > Approved
resource "turbot_policy_setting" "aws_iam_user_approved" {
  resource = turbot_policy_pack.main.id
  type     = "tmod:@turbot/aws-iam#/policy/types/userApproved"
  value    = "Check: Approved"
  # value    = "Enforce: Delete unapproved"
  # value    = "Enforce: Delete unapproved if new"
}

# AWS > IAM > User > Approved > Custom
# Reads the IAM credential report: every MFA type counts, and a user with no console password needs no MFA
resource "turbot_policy_setting" "aws_iam_user_approved_custom" {
  resource       = turbot_policy_pack.main.id
  type           = "tmod:@turbot/aws-iam#/policy/types/userApprovedCustom"
  template_input = <<-EOT
    - |
      {
        account {
          turbot {
            id
          }
        }
      }
    - |
      {
        user {
          UserName: get(path: "UserName")
        }
        resources(filter: "resourceId:{{ $.account.turbot.id }} resourceTypeId:'tmod:@turbot/aws-iam#/resource/types/credentialReport' resourceTypeLevel:self") {
          items {
            credentialInfo: get(path: "credentialInfo")
          }
        }
      }
  EOT
  template       = <<-EOT
    {%- set report = $.resources.items[0].credentialInfo if ($.resources.items | length) else null -%}
    {%- set info = report[$.user.UserName] if (report and $.user.UserName) else null -%}
    {%- if not info -%}

      {%- set data = {
          "title": "MFA",
          "result": "Skip",
          "message": "User is not in the IAM credential report yet"
      } -%}

    {%- elif info.mfa_active == "true" -%}

      {%- set data = {
          "title": "MFA",
          "result": "Approved",
          "message": "User has MFA enabled"
      } -%}

    {%- elif info.password_enabled == "false" -%}

      {%- set data = {
          "title": "MFA",
          "result": "Approved",
          "message": "User has no console password, so MFA is not needed"
      } -%}

    {%- else -%}

      {%- set data = {
          "title": "MFA",
          "result": "Not approved",
          "message": "User has a console password and MFA is not enabled"
      } -%}

    {%- endif -%}
    {{ data | json }}
  EOT
}
