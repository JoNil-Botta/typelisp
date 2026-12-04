(import git_checkout_plan_core as plan)

(define (read-entries [value : (& plan.Plan)]) : i64
  value.usage.entries)