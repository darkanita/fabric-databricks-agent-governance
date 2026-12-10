output "catalog" {
  value = databricks_catalog.this.name
}

output "warehouse_id" {
  value = databricks_sql_endpoint.agent.id
}

output "model_service" {
  description = "Full name to pass as the OpenAI `model` when calling /ai-gateway/mlflow/v1."
  value       = "${databricks_catalog.this.name}.${databricks_schema.agent.name}.${databricks_ai_gateway_model_service.agent_llm.model_service_id}"
}

output "fabric_mirror_id" {
  value = try(fabric_mirrored_azure_databricks_catalog.this[0].id, "")
}
