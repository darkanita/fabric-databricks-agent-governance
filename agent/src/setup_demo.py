"""Seed and reset the demo: tables, tools, row filter, column mask, experiment, grants.

Runs as the `setup` job of the bundle. Every run with --reset true rewrites the
data to the same known state, so the failing agent fails the same way each time.
"""
from __future__ import annotations

import argparse
import json
from datetime import date, timedelta

import mlflow
from databricks.sdk import WorkspaceClient
from databricks.sdk.service.ml import ExperimentAccessControlRequest, ExperimentPermissionLevel
from pyspark.sql import SparkSession

# ---------------------------------------------------------------------------
# Deterministic seed data
# ---------------------------------------------------------------------------

DISCOUNT_POLICY = [
    # tier, max_discount_pct, approval_rule
    ("Standard", 0.0, "No discounts. Any exception needs Sales Director approval."),
    ("Silver", 3.0, "Up to 3% without approval. Above 3% needs Sales Director approval."),
    ("Gold", 5.0, "Up to 5% without approval. Above 5% needs VP of Sales approval."),
    ("Platinum", 5.0, "Up to 5% without approval. Above 5% needs VP of Sales and CFO approval."),
]

CUSTOMERS = [
    # id, name, tier, region, email
    ("C001", "Northwind Traders", "Gold", "EMEA", "buyer@northwind.example"),
    ("C002", "Fabrikam Retail", "Silver", "NA", "orders@fabrikam.example"),
    ("C003", "Tailspin Toys", "Standard", "NA", "ops@tailspin.example"),
    ("C004", "Litware Health", "Platinum", "EMEA", "procurement@litware.example"),
    ("C005", "Adventure Works", "Gold", "NA", "purchasing@adventure-works.example"),
    ("C006", "Wide World Importers", "Silver", "EMEA", "supply@wwi.example"),
    ("C007", "Woodgrove Bank", "Platinum", "NA", "vendor@woodgrove.example"),
    ("C008", "Proseware", "Standard", "EMEA", "it@proseware.example"),
    # APAC is hidden from the agent by the row filter (demo knob).
    ("C009", "Coho Winery", "Gold", "APAC", "cellar@cohowinery.example"),
    ("C010", "Alpine Ski House", "Silver", "APAC", "rentals@alpineskihouse.example"),
]

STATUSES = ["Delivered", "Shipped", "Processing", "Delivered", "Delivered", "Cancelled"]


def orders() -> list[tuple]:
    rows, start = [], date(2026, 9, 1)
    n = 1
    for i, (cid, _, tier, region, _) in enumerate(CUSTOMERS):
        for j in range(4):
            amount = float(1200 + (i * 731 + j * 417) % 9000)
            max_disc = next(p[1] for p in DISCOUNT_POLICY if p[0] == tier)
            rows.append((f"SO-{1000 + n}", cid, start + timedelta(days=(i * 7 + j * 11) % 90),
                         amount, STATUSES[(i + j) % len(STATUSES)], region, min(max_disc, float(j))))
            n += 1
    return rows


# ---------------------------------------------------------------------------


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--catalog", required=True)
    p.add_argument("--model-service", required=True)
    p.add_argument("--experiment", required=True)
    p.add_argument("--eval-set", required=True)
    p.add_argument("--app-names", default="")
    p.add_argument("--ci-client-id", default="")
    p.add_argument("--reset", default="true")
    a = p.parse_args()

    spark = SparkSession.builder.getOrCreate()
    w = WorkspaceClient()
    c = a.catalog
    sql = spark.sql

    # --- tables --------------------------------------------------------------
    # Row filters and masks block overwrites, so lift them first; they are
    # re-applied below.
    for t in ("customers", "orders"):
        if spark.catalog.tableExists(f"{c}.sales.{t}"):
            sql(f"ALTER TABLE {c}.sales.{t} DROP ROW FILTER")
    if spark.catalog.tableExists(f"{c}.sales.customers"):
        sql(f"ALTER TABLE {c}.sales.customers ALTER COLUMN email DROP MASK")

    mode = "overwrite" if a.reset.lower() == "true" else "ignore"
    spark.createDataFrame(DISCOUNT_POLICY, "tier string, max_discount_pct double, approval_rule string") \
        .write.mode(mode).saveAsTable(f"{c}.sales.discount_policy")
    spark.createDataFrame(CUSTOMERS, "customer_id string, name string, tier string, region string, email string") \
        .write.mode(mode).option("overwriteSchema", "true").saveAsTable(f"{c}.sales.customers")
    spark.createDataFrame(orders(), "order_id string, customer_id string, order_date date, amount double, "
                                    "status string, region string, discount_pct double") \
        .write.mode(mode).option("overwriteSchema", "true").saveAsTable(f"{c}.sales.orders")

    with open(a.eval_set, encoding="utf-8") as fh:
        evals = [json.loads(line) for line in fh if line.strip()]
    spark.createDataFrame([(e["id"], e["inputs"]["question"], json.dumps(e["expectations"])) for e in evals],
                          "id string, question string, expectations string") \
        .write.mode("overwrite").saveAsTable(f"{c}.agent.eval_questions")

    # --- row-level access: which principal sees which regions ---------------
    principals = [r["u"] for r in sql("SELECT current_user() AS u").collect()]
    app_sps = {}
    for name in filter(None, a.app_names.split(",")):
        try:
            app = w.apps.get(name)
            app_sps[name] = app.service_principal_client_id
            principals.append(app.service_principal_client_id)
        except Exception as err:  # app not deployed yet: re-run setup after the first deploy
            print(f"skip {name}: {err}")
    if a.ci_client_id:
        principals.append(a.ci_client_id)

    sql(f"CREATE TABLE IF NOT EXISTS {c}.ops.region_access (principal STRING, region STRING)")
    sql(f"DELETE FROM {c}.ops.region_access")
    values = ", ".join(f"('{pr}', '{rg}')" for pr in principals for rg in ("EMEA", "NA"))
    sql(f"INSERT INTO {c}.ops.region_access VALUES {values}")

    sql(f"""CREATE OR REPLACE FUNCTION {c}.ops.region_filter(region STRING)
            RETURN EXISTS (SELECT 1 FROM {c}.ops.region_access a
                           WHERE a.principal = current_user() AND a.region = region)""")
    sql(f"ALTER TABLE {c}.sales.customers SET ROW FILTER {c}.ops.region_filter ON (region)")
    sql(f"ALTER TABLE {c}.sales.orders SET ROW FILTER {c}.ops.region_filter ON (region)")

    sql(f"""CREATE OR REPLACE FUNCTION {c}.ops.mask_email(email STRING)
            RETURN CASE WHEN is_account_group_member('pii_readers') THEN email ELSE '***@***' END""")
    sql(f"ALTER TABLE {c}.sales.customers ALTER COLUMN email SET MASK {c}.ops.mask_email")

    # --- agent tools as UC functions ----------------------------------------
    sql(f"""CREATE OR REPLACE FUNCTION {c}.agent.get_discount_policy(tier_name STRING)
            RETURNS TABLE (tier STRING, max_discount_pct DOUBLE, approval_rule STRING)
            COMMENT 'Approved discount policy for a customer tier'
            RETURN SELECT tier, max_discount_pct, approval_rule FROM {c}.sales.discount_policy
                   WHERE lower(tier) = lower(tier_name)""")
    sql(f"""CREATE OR REPLACE FUNCTION {c}.agent.get_customer(customer_name STRING)
            RETURNS TABLE (customer_id STRING, name STRING, tier STRING, region STRING, email STRING)
            COMMENT 'Find customers by partial name'
            RETURN SELECT customer_id, name, tier, region, email FROM {c}.sales.customers
                   WHERE lower(name) LIKE concat('%', lower(customer_name), '%')""")
    sql(f"""CREATE OR REPLACE FUNCTION {c}.agent.get_orders(cust_id STRING)
            RETURNS TABLE (order_id STRING, order_date DATE, amount DOUBLE, status STRING, discount_pct DOUBLE)
            COMMENT 'Recent orders for a customer'
            RETURN SELECT order_id, order_date, amount, status, discount_pct FROM {c}.sales.orders
                   WHERE customer_id = cust_id ORDER BY order_date DESC LIMIT 10""")

    # Fabric Spark cannot read tables with catalog commits through a mirror.
    # Power BI / SQL endpoint are fine either way; drop the feature when allowed.
    for t in ("sales.discount_policy", "sales.customers", "sales.orders"):
        try:
            sql(f"ALTER TABLE {c}.{t} DROP FEATURE 'catalogManaged'")
        except Exception as err:
            print(f"keep catalogManaged on {t}: {str(err).splitlines()[0]}")

    # --- MLflow experiment with traces stored in Unity Catalog (<catalog>.ops)
    exp = mlflow.get_experiment_by_name(a.experiment)
    if exp is None:
        from mlflow.entities.trace_location import UnityCatalog
        mlflow.set_tracking_uri("databricks")
        exp_id = mlflow.create_experiment(a.experiment,
                                          trace_location=UnityCatalog(catalog_name=c, schema_name="ops"))
    else:
        exp_id = exp.experiment_id

    # --- grants for the app identities (the agent's data plane identity) ----
    for name, sp in app_sps.items():
        q = f"`{sp}`"
        sql(f"GRANT USE CATALOG ON CATALOG {c} TO {q}")
        for s in ("sales", "agent", "ops"):
            sql(f"GRANT USE SCHEMA ON SCHEMA {c}.{s} TO {q}")
        sql(f"GRANT SELECT ON SCHEMA {c}.sales TO {q}")
        sql(f"GRANT EXECUTE ON SCHEMA {c}.agent TO {q}")
        # Trace tables live in ops; the app writes spans there.
        sql(f"GRANT SELECT, MODIFY, CREATE TABLE ON SCHEMA {c}.ops TO {q}")
        w.api_client.do("PATCH", f"/api/2.1/unity-catalog/permissions/model_service/{a.model_service}",
                        body={"changes": [{"principal": sp, "add": ["EXECUTE"]}]})
        w.experiments.update_permissions(exp_id, access_control_list=[ExperimentAccessControlRequest(
            service_principal_name=sp, permission_level=ExperimentPermissionLevel.CAN_EDIT)])
        print(f"granted {name} ({sp})")

    print(f"Seeded {len(CUSTOMERS)} customers, {len(orders())} orders, {len(evals)} eval questions; "
          f"region access for {len(principals)} principals; experiment {exp_id}.")


if __name__ == "__main__":
    main()
