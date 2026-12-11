import marimo

__generated_with = "0.23.16"
app = marimo.App(width="medium")


@app.cell
def _():
    import uuid

    import common
    from pyspark.sql.types import LongType, StringType, StructField, StructType

    # Idempotent (GET first), and sends UC_TOKEN when auth is enabled.
    catalog = common.ensure_catalog("ci", comment="Catalog created by the CI smoke notebooks")

    spark = common.initialize(
        app_name="UnityCatalogPlaygroundCISmoke",
        catalog=catalog,
    )
    table = f"smoke.events_{uuid.uuid4().hex[:12]}"

    try:
        spark.sql(f"CREATE SCHEMA IF NOT EXISTS {catalog}.smoke")

        schema = StructType(
            [
                StructField("id", LongType(), nullable=False),
                StructField("value", StringType(), nullable=False),
            ]
        )
        properties = {"delta.feature.catalogManaged": "supported"}
        common.create_table_using_sql(table, schema, properties, spark)

        rows = [(1, "hello"), (2, "unity-catalog")]
        dataframe = spark.createDataFrame(rows, schema=schema)
        dataframe.write.format("delta").mode("append").saveAsTable(table)

        count = spark.table(table).count()
        assert count == len(rows), f"expected {len(rows)} rows, found {count}"
        spark.sql(f"DROP TABLE {table}")
        print(f"CI_NOTEBOOK_SMOKE_OK rows={count}")
    finally:
        spark.stop()

    return


if __name__ == "__main__":
    app.run()
