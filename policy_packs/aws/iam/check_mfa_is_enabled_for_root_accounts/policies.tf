# AWS > IAM > Root > Approved
resource "turbot_policy_setting" "aws_iam_root_approved" {
  resource = turbot_policy_pack.main.id
  type     = "tmod:@turbot/aws-iam#/policy/types/rootApproved"
  value    = "Check: Approved"
}

# AWS > IAM > Root > Approved > Custom
# A root user with no password and no active access keys (centralized root access) cannot sign in, so it needs no MFA
resource "turbot_policy_setting" "aws_iam_root_approved_custom" {
  resource       = turbot_policy_pack.main.id
  type           = "tmod:@turbot/aws-iam#/policy/types/rootApprovedCustom"
  template_input = <<-EOT
    {
      root {
        mfaActive: get(path: "mfa_active")
        passwordEnabled: get(path: "password_enabled")
        accessKey1Active: get(path: "access_key_1_active")
        accessKey2Active: get(path: "access_key_2_active")
      }
    }
    EOT
  template       = <<-EOT
    {%- set r = $.root -%}
    {%- if not r or not r.mfaActive -%}

      {%- set data = {
          "title": "MFA Enabled",
          "result": "Skip",
          "message": "No data for MFA yet"
      } -%}

    {%- elif r.mfaActive == "true" -%}

      {%- set data = {
          "title": "MFA Enabled",
          "result": "Approved",
          "message": "MFA is enabled on root account"
      } -%}

    {%- elif r.passwordEnabled == "false" and r.accessKey1Active == "false" and r.accessKey2Active == "false" -%}

      {%- set data = {
          "title": "MFA Enabled",
          "result": "Approved",
          "message": "Root account has no password and no active access keys, so MFA is not needed"
      } -%}

    {%- else -%}

      {%- set data = {
          "title": "MFA Enabled",
          "result": "Not approved",
          "message": "MFA is not enabled on root account"
      } -%}

    {%- endif -%}
    {{ data | json }}
    EOT
}
