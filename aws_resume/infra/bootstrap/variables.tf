variable "aws_region" {
  description = "Region for bootstrap resources. Must be us-east-1: billing metrics only exist there (ADR-0010) and the rest of the stack lives there (owner decision 2)."
  type        = string
  default     = "us-east-1"
}

variable "alert_email" {
  description = "Email address for budget and billing alerts. Set it in terraform.tfvars (gitignored) so the address never lands in Git."
  type        = string
}

variable "monthly_budget_usd" {
  description = "Monthly AWS Budget limit in USD (ADR-0007). Account-wide, so sibling projects count too."
  type        = number
  default     = 5
}

variable "billing_alarm_threshold_usd" {
  description = "EstimatedCharges alarm threshold in USD (ADR-0010 backstop). Faster signal than Budgets, still hours behind real spend."
  type        = number
  default     = 10
}

variable "activate_cost_allocation_tag" {
  description = "Activate `Project` as a cost allocation tag. Leave false on the first apply: AWS only allows activating a tag key after it has appeared in billing data (up to ~24h after the first tagged resource exists)."
  type        = bool
  default     = false
}
