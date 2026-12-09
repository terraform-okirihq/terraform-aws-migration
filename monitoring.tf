# ============================================
# MONITORING: DASHBOARD, REPLICATION LAG, COST BUDGET
# ============================================

locals {
  dashboard_on  = coalesce(var.monitoring.dashboard, local.s.dashboard)
  lag_alarms_on = var.monitoring.replication_lag_seconds > 0
  budget_on     = var.monitoring.budget_monthly_usd != null

  # Instance-based DMS tasks publish per-task metrics under the instance identifier and the task's resource ID
  # (the last part of its ARN, not the task name). Full-load-only tasks have no change capture, so no lag.
  dms_instance_id    = try(aws_dms_replication_instance.main[0].replication_instance_id, null)
  dms_task_metric_id = { for k, t in aws_dms_replication_task.main : k => element(reverse(split(":", t.replication_task_arn)), 0) }
  cdc_tasks          = { for k, d in local.instance_dbs : k => d if d.mode != "full-load" }

  # DataSync metrics use the task ID (task-...), the last part of the task ARN.
  datasync_task_ids = { for k, t in aws_datasync_task.main : k => element(reverse(split("/", t.arn)), 0) }
}

# --------------------------------------------
# Alarms (to the alerts topic)
# --------------------------------------------

# Change capture falling behind: cutover would lose more writes, or the source is producing changes faster than
# DMS can apply them. Lag near zero is the signal that a database is ready to cut over.
resource "aws_cloudwatch_metric_alarm" "dms_lag" {
  for_each = local.lag_alarms_on ? local.cdc_tasks : {}

  alarm_name        = "${local.prefix}-dms-${each.key}-lag"
  alarm_description = "DMS replication for ${each.key} is more than ${var.monitoring.replication_lag_seconds}s behind the source. Check CDCLatencySource (reading the source) vs CDCLatencyTarget (applying to the target)."
  namespace         = "AWS/DMS"
  metric_name       = "CDCLatencyTarget"
  dimensions = {
    ReplicationInstanceIdentifier = local.dms_instance_id
    ReplicationTaskIdentifier     = local.dms_task_metric_id[each.key]
  }
  statistic           = "Average"
  period              = 300
  evaluation_periods  = 3
  threshold           = var.monitoring.replication_lag_seconds
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching" # a stopped task publishes nothing
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  tags                = merge(local.tags, { Database = each.key })
}

# A full replication instance disk stops every task on it.
resource "aws_cloudwatch_metric_alarm" "dms_storage" {
  count = length(aws_dms_replication_instance.main)

  alarm_name          = "${local.prefix}-dms-storage-low"
  alarm_description   = "DMS replication instance ${local.dms_instance_id} has less than 10% of its ${local.s.dms_instance_storage} GB storage free. Raise overrides.dms_instance_storage before tasks fail."
  namespace           = "AWS/DMS"
  metric_name         = "FreeStorageSpace"
  dimensions          = { ReplicationInstanceIdentifier = local.dms_instance_id }
  statistic           = "Minimum"
  period              = 300
  evaluation_periods  = 2
  threshold           = local.s.dms_instance_storage * 1073741824 * 0.1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "missing"
  alarm_actions       = [aws_sns_topic.alerts.arn]
  ok_actions          = [aws_sns_topic.alerts.arn]
  tags                = local.tags
}

# --------------------------------------------
# Dashboard
# --------------------------------------------
locals {
  alarm_arns = concat(
    [for a in aws_cloudwatch_metric_alarm.dms_lag : a.arn],
    aws_cloudwatch_metric_alarm.dms_storage[*].arn,
    aws_cloudwatch_metric_alarm.vpn_down[*].arn,
  )

  # Each graph is shown only when its part of the migration exists.
  dashboard_graph_candidates = [
    {
      show  = length(local.cdc_tasks) > 0
      title = "DMS change-capture lag (seconds)"
      stat  = "Average"
      metrics = flatten([for k, d in local.cdc_tasks : [
        ["AWS/DMS", "CDCLatencySource", "ReplicationInstanceIdentifier", local.dms_instance_id, "ReplicationTaskIdentifier", local.dms_task_metric_id[k], { label = "${k} source" }],
        ["AWS/DMS", "CDCLatencyTarget", "ReplicationInstanceIdentifier", local.dms_instance_id, "ReplicationTaskIdentifier", local.dms_task_metric_id[k], { label = "${k} target" }],
      ]])
    },
    {
      show  = length(local.instance_dbs) > 0
      title = "DMS full-load throughput (rows/s)"
      stat  = "Average"
      metrics = [for k, d in local.instance_dbs :
        ["AWS/DMS", "FullLoadThroughputRowsTarget", "ReplicationInstanceIdentifier", local.dms_instance_id, "ReplicationTaskIdentifier", local.dms_task_metric_id[k], { label = k }]
      ]
    },
    {
      show  = length(local.instance_dbs) > 0
      title = "DMS replication instance"
      stat  = "Average"
      metrics = [
        ["AWS/DMS", "CPUUtilization", "ReplicationInstanceIdentifier", local.dms_instance_id, { label = "CPU %" }],
        ["AWS/DMS", "FreeStorageSpace", "ReplicationInstanceIdentifier", local.dms_instance_id, { label = "free storage (bytes)", yAxis = "right" }],
      ]
    },
    {
      show    = length(local.datasync_task_ids) > 0
      title   = "DataSync bytes transferred"
      stat    = "Sum"
      metrics = [for k, id in local.datasync_task_ids : ["AWS/DataSync", "BytesTransferred", "TaskId", id, { label = k }]]
    },
    {
      show    = length(local.datasync_task_ids) > 0
      title   = "DataSync files transferred"
      stat    = "Sum"
      metrics = [for k, id in local.datasync_task_ids : ["AWS/DataSync", "FilesTransferred", "TaskId", id, { label = k }]]
    },
    {
      show  = local.vpn_on
      title = "VPN to the data centre"
      stat  = "Maximum"
      metrics = local.vpn_on ? [
        ["AWS/VPN", "TunnelState", "VpnId", aws_vpn_connection.onprem[0].id, { label = "tunnels up (1 = at least one)" }],
        ["AWS/VPN", "TunnelDataIn", "VpnId", aws_vpn_connection.onprem[0].id, { label = "bytes in", stat = "Sum", yAxis = "right" }],
        ["AWS/VPN", "TunnelDataOut", "VpnId", aws_vpn_connection.onprem[0].id, { label = "bytes out", stat = "Sum", yAxis = "right" }],
      ] : null
    },
  ]
  dashboard_graphs = [for g in local.dashboard_graph_candidates : g if g.show]

  dashboard_notes = join("\n", compact([
    "# ${local.prefix} migration",
    "Every DMS and DataSync state change, alarm and budget alert goes to the SNS topic `${local.prefix}-alerts`. Cutover runbook: `terraform output summary`.",
    length(local.serverless_dbs) > 0 ? "DMS Serverless replications (${join(", ", sort(keys(local.serverless_dbs)))}): lag and throughput are on each replication's page in the DMS console." : "",
    local.has.servers ? "Servers: replication progress and lag are in the Application Migration Service console (Source servers)." : "",
  ]))

  dashboard_body = jsonencode({
    widgets = concat(
      [{
        type       = "text"
        x          = 0
        y          = 0
        width      = 24
        height     = 3
        properties = { markdown = local.dashboard_notes }
      }],
      length(local.alarm_arns) > 0 ? [{
        type       = "alarm"
        x          = 0
        y          = 3
        width      = 24
        height     = 3
        properties = { title = "Alarms", alarms = local.alarm_arns }
      }] : [],
      [for i, g in local.dashboard_graphs : {
        type   = "metric"
        x      = (i % 2) * 12
        y      = 6 + floor(i / 2) * 6
        width  = 12
        height = 6
        properties = {
          title   = g.title
          region  = local.region
          view    = "timeSeries"
          stacked = false
          stat    = g.stat
          period  = 300
          metrics = g.metrics
        }
      }],
    )
  })
}

resource "aws_cloudwatch_dashboard" "migration" {
  count          = local.dashboard_on ? 1 : 0
  dashboard_name = local.prefix
  dashboard_body = local.dashboard_body
}

# --------------------------------------------
# Cost budget
# --------------------------------------------
# Measures resources tagged MigrationStack = <name>-<env>-mig. Billing only sees a tag once it is activated as a
# cost allocation tag (Billing > Cost allocation tags), which can take up to 24 hours after the first resources exist.
resource "aws_budgets_budget" "migration" {
  count = local.budget_on ? 1 : 0

  name         = "${local.prefix}-monthly"
  budget_type  = "COST"
  limit_amount = format("%.2f", var.monitoring.budget_monthly_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "TagKeyValue"
    values = [format("user:MigrationStack$%s", local.prefix)]
  }

  dynamic "notification" {
    for_each = toset(distinct(var.monitoring.budget_alert_percents))
    content {
      notification_type         = "ACTUAL"
      comparison_operator       = "GREATER_THAN"
      threshold                 = notification.value
      threshold_type            = "PERCENTAGE"
      subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
    }
  }

  notification {
    notification_type         = "FORECASTED"
    comparison_operator       = "GREATER_THAN"
    threshold                 = 100
    threshold_type            = "PERCENTAGE"
    subscriber_sns_topic_arns = [aws_sns_topic.alerts.arn]
  }

  depends_on = [aws_sns_topic_policy.alerts]
}
