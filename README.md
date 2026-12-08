# E-Commerce Analytics Mart

![CI](https://github.com/suryalionael/dbt-ecommerce-analytics-mart/actions/workflows/ci.yml/badge.svg)

A dbt project turning the real [Olist Brazilian E-Commerce dataset](https://www.kaggle.com/datasets/olistbr/brazilian-ecommerce)
(Kaggle) into a single source of truth for revenue, customers, and product
performance. **No synthetic or generated data is used anywhere.**

## Table of contents

- [Overview](#overview)
- [Analytics layer](#analytics-layer)
- [Architecture](#architecture)
- [Data lineage](#data-lineage)
- [Technologies](#technologies)
- [Folder structure](#folder-structure)
- [Key design decisions](#key-design-decisions)
- [Local setup](#local-setup)
- [CI](#ci)
- [Testing & data quality](#testing--data-quality)
- [dbt docs](#dbt-docs)
- [BI consumption](#bi-consumption)
- [Lessons learned](#lessons-learned)

## Overview

Three consumer-facing marts, all derived from the same real order-item data
with a single revenue definition:

- **`fct_orders`** (`marts/core`) — order-line grain fact table.
- **`dim_products`** (`marts/core`) — product dimension with sales rollups.
- **`dim_customers`** (`marts/customer`) — customer lifetime value/recency.
- **`fct_revenue_monthly`** (`marts/finance`) — the official monthly revenue metric layer.
- **`marts/analytics`** — six window-function and CASE-driven marts: RFM segments, cohort retention, monthly growth, category product ranks, product Pareto/ABC, and customer order gaps. Findings: [`docs/ANALYTICAL_FINDINGS.md`](docs/ANALYTICAL_FINDINGS.md).

## Analytics layer

`models/marts/analytics/` answers the questions the core marts could not:
who is valuable, who is leaving, how concentrated revenue is, and how long
customers wait between orders. Every model is a `table`, uses `ref()`, and
starts with a comment block stating the business question, grain, metric
definitions, and limitations.

| Model | Grain | Window / CASE logic |
|---|---|---|
| `mart_customer_rfm` | customer_unique_id | `NTILE(5)` scores, `CASE` segments |
| `mart_cohort_retention` | cohort month × months since first purchase | `DATE_TRUNC`, cohort joins |
| `mart_revenue_growth` | calendar month | `LAG`, running `SUM() OVER`, 3-month `AVG() OVER` |
| `mart_product_rank_by_category` | top-3 product per category | `ROW_NUMBER`, `RANK` |
| `mart_product_pareto` | product with sales | running `SUM() OVER`, ABC `CASE` |
| `mart_order_gaps` | repeat order per customer | `LAG`, `PERCENTILE_CONT` |

Run just this layer:

```bash
dbt build --select analytics
```

The headline results, with the exact numbers from this dataset, are in
[`docs/ANALYTICAL_FINDINGS.md`](docs/ANALYTICAL_FINDINGS.md). Short version:
repeat purchasing is rare (3.1% of customers), the At Risk RFM segment holds
24.2% of revenue, month-1 retention is 0.46%, and 28.1% of products generate
80.0% of revenue.

## Architecture

```mermaid
flowchart LR
    subgraph Source["Kaggle: Olist CSVs"]
        CSV[("seeds/raw/olist/*.csv")]
    end
    CSV -->|"Postgres COPY\ndocker/init/01_init_raw.sql"| RAW[("raw.* tables\n(Postgres)")]
    RAW -->|dbt source| STG["staging\n(views, 1:1 cleaning)"]
    STG --> INT["intermediate\n(views, joins/enrichment)"]
    INT --> MARTS["marts\n(tables: core, customer, finance)"]
    MARTS -->|Postgres connector| BI["Power BI"]
    MARTS --> DOCS["dbt docs"]
```

Full write-up (including *why* each architectural choice was made): [`docs/overview.md`](docs/overview.md).

## Data lineage

```mermaid
flowchart TB
    stg_customers --> int_orders_enriched
    stg_orders --> int_orders_enriched
    stg_orders --> int_order_items_enriched
    stg_order_items --> int_order_items_enriched
    stg_customers --> int_order_items_enriched
    stg_products --> int_products_enriched
    stg_product_category_translation --> int_products_enriched
    int_products_enriched --> int_order_items_enriched
    int_order_items_enriched --> int_customer_lifetime
    int_order_items_enriched --> fct_orders
    fct_orders --> dim_products
    fct_orders --> fct_revenue_monthly
    int_customer_lifetime --> dim_customers
    fct_orders --> mart_customer_rfm
    fct_orders --> mart_cohort_retention
    fct_orders --> mart_order_gaps
    fct_revenue_monthly --> mart_revenue_growth
    fct_orders --> mart_product_pareto
    fct_orders --> mart_product_rank_by_category
    dim_products --> mart_product_rank_by_category
```

This is a simplified, hand-maintained summary — the authoritative,
always-current lineage graph is the interactive DAG in `dbt docs generate`
(see [dbt docs](#dbt-docs) below).

## Technologies

| Tool | Role |
|---|---|
| [dbt-core](https://github.com/dbt-labs/dbt-core) 1.8.x + `dbt-postgres` | Transformation, testing, documentation |
| PostgreSQL 16 | Warehouse |
| Docker Compose | Local Postgres + pgAdmin |
| pgAdmin | Database browser |
| GitHub Actions | CI (build + test + docs on every push/PR) |
| Power BI | BI layer, connects to the `marts` schema only |
| `dbt_utils` | Generic test macros (`accepted_range`, `unique_combination_of_columns`, etc.) |

## Folder structure

```
models/
  staging/        stg_*        1:1 cleaned mapping of raw Olist tables, no joins
  intermediate/    int_*        joins/enrichment, no KPI calculations
  marts/
    core/          fct_orders, dim_products
    customer/      dim_customers
    finance/       fct_revenue_monthly
    analytics/     RFM, cohort retention, revenue growth, product ranks, Pareto/ABC, order gaps
  marts/_exposures.yml   Power BI exposure declaration
seeds/raw/olist/   real Olist CSVs (git-tracked), loaded via docker/init/01_init_raw.sql
seed_data/         empty on purpose - see dbt_project.yml comment on seed-paths
docker/init/       Postgres bootstrap: creates `raw` schema, COPYs the CSVs in
tests/             singular data-quality tests + their documentation (_tests.yml)
macros/            order_line_revenue() (the one revenue formula), no_negative_revenue
                    generic test, both documented in macros/_macros.yml
docs/overview.md    dbt doc blocks: architecture, lineage, KPI + grain definitions
```

Full per-file breakdown: [`docs/overview.md`](docs/overview.md#folder-structure).

## Key design decisions

These are covered in depth in [`docs/overview.md`](docs/overview.md); summarized here:

- **Order-line grain for `fct_orders`**, not order-level — no information
  loss, and every downstream model (`dim_products`, `fct_revenue_monthly`)
  aggregates up from one single grain instead of each reinventing its own
  rollup.
- **`customer_unique_id`, not raw `customer_id`, for `dim_customers`** —
  Olist mints a new `customer_id` per order, so aggregating on it would
  make every customer show exactly 1 lifetime order. `dim_customers.customer_id`
  is populated from `customer_unique_id`; join it to `fct_orders` via
  `fct_orders.customer_unique_id = dim_customers.customer_id`.
- **Revenue = `price + freight_value`**, defined once in
  `fct_orders.revenue` via the `order_line_revenue()` macro. Every other
  revenue-shaped number (`lifetime_spend`, `total_revenue`) is a `sum()` of
  that column, never a redefinition.
- **Active customer** = distinct `customer_unique_id` with at least one
  order line purchased in the given month, regardless of order status. See
  [Known Data Quality Findings](#testing--data-quality) for why order
  status isn't filtered.
- **Raw CSVs via Postgres `COPY`, not `dbt seed`** — `dbt seed` inserts
  row-by-row and doesn't scale to Olist's 100k+ row tables (an early
  version of this project auto-seeded them by accident and a `dbt build`
  went from ~2 seconds to ~200+ seconds; see [Lessons learned](#lessons-learned)).
- **`table`, not `incremental`, materialization for marts** — Olist is a
  static historical extract with no new orders landing daily, and the full
  rebuild costs a couple of seconds. Revisit if this ever becomes a live
  feed.

## Local setup

1. Get the real data (already done if you have `seeds/raw/olist/*.csv`):
   ```bash
   kaggle datasets download -d olistbr/brazilian-ecommerce -p seeds/raw/olist --unzip
   ```
2. Start Postgres + pgAdmin (Postgres auto-loads the raw CSVs on first boot
   via `docker-entrypoint-initdb.d`):
   ```bash
   docker compose up -d postgres pgadmin
   ```
3. Run dbt against it — either from your host (with `dbt-postgres` installed
   and env vars set per `.env.example`) or inside the provided container.
   **Pin `dbt-core`/`dbt-postgres` to `<1.9`** — newer releases can resolve
   to the "Fusion" engine preview, which doesn't support the Postgres
   adapter yet (see [Lessons learned](#lessons-learned)):
   ```bash
   docker compose up -d dbt
   docker compose exec dbt bash -c "dbt deps && dbt build"
   docker compose exec dbt dbt docs generate
   docker compose exec dbt dbt docs serve --port 8081
   ```
4. pgAdmin: http://localhost:8080 (login via `PGADMIN_EMAIL`/`PGADMIN_PASSWORD`,
   defaults `admin@admin.com` / `admin`). Add a server pointing at host
   `postgres`, port `5432`, db `olist`.
5. Power BI / any BI tool: connect to Postgres `localhost:5432`, database
   `olist`, schema `marts` only.

If port 5432 is already taken by a local Postgres, set `POSTGRES_PORT` (for
example `POSTGRES_PORT=5435`) before `docker compose up` and before running
dbt; both read it from the environment.

The raw Olist CSVs under `seeds/raw/olist/` are tracked in git (about
126 MB) because CI and `docker/init/01_init_raw.sql` load them directly.
If repository size becomes a problem, the migration path is Git LFS or
downloading the dataset in CI.

### Resetting the database

The raw CSVs are loaded once, on the Postgres container's first boot, via
`docker-entrypoint-initdb.d`. To reload from scratch:
```bash
docker compose down -v   # drops the pgdata volume
docker compose up -d postgres
```

## CI

`.github/workflows/ci.yml` runs on every push and pull request against
`main`:

1. Spins up a disposable Postgres 16 service container.
2. Loads the real Olist CSVs into it using the *exact same*
   `docker/init/01_init_raw.sql` script used locally (single source of
   truth for the raw-load logic, no drift between local and CI).
3. Installs `dbt-postgres` (pinned `<1.9`) and runs `dbt deps`.
4. Runs `dbt build` — models + all data tests, in DAG order.
5. Runs `dbt docs generate` to confirm the docs site still builds.

CI is expected to pass fully except the documented `customer_spend_accuracy`
warning (see below) — that's a `WARN`, not an `ERROR`, so it doesn't fail
the build.

## Testing & data quality

- **Generic**: `not_null`, `unique`, `relationships`,
  `dbt_utils.accepted_range`, `dbt_utils.unique_combination_of_columns`.
- **Custom generic**: `no_negative_revenue` (`macros/tests/`) — applied to
  every price/freight/revenue/spend column across the marts.
- **Custom singular** (documented in `tests/_tests.yml`):
  - `order_revenue_consistency` (**error**) — `fct_orders.revenue` summed
    per order must exactly match `price + freight_value` summed
    independently from `stg_order_items`. Both sides derive from the same
    source rows with no aggregation in between, so any drift means a join
    upstream fanned rows out - a pipeline bug, not a real-world issue.
  - `customer_spend_accuracy` (**warn**) — `dim_customers.lifetime_spend`
    vs. actual amounts paid (`olist_order_payments`).

### Known data quality findings

`customer_spend_accuracy` currently flags **293 of 95,419 compared
customers (~0.3%)** where the amount they actually paid diverges from
their item-based spend by more than 5%, with a R$1 floor so small-basket
rounding doesn't trigger it. The total gap is R$23,731.18; 282 customers
paid more than their item spend and 11 paid less. The median gap is
R$14.12 and the largest is R$6,368.68.

Breaking the 293 down by cause:

| Cause | Customers | Gap (R$) | Share of gap |
|---|---|---|---|
| Payment recorded on an order with **no item rows** (canceled / unavailable) | 83 | 20,722.58 | 87.3% |
| Paid **more** than `price + freight` on an order with items | 199 | 2,860.38 | 12.1% |
| Paid **less** than `price + freight` on an order with items | 11 | 148.22 | 0.6% |

- **Most of the money is not interest.** Olist keeps payment rows for
  canceled and unavailable orders whose item rows are missing.
  `lifetime_spend` is built from items, so it can't see those orders and
  the customer looks over-paid by exactly the payment amount. In the three
  largest cases the canceled order repeats the delivered order's amount to
  the cent. Leaving those payments out would still flag 211 customers.
- **Most of the customers fit the installment pattern.** All 199
  over-paid item orders used more than one installment (88% of flagged
  customers did, against 52% of all customers). That is consistent with
  card installment interest, but Olist doesn't itemize interest, so it's
  an inference rather than a proven cause.
- **Known limitation.** The test inner-joins to `dim_customers`, which
  only contains customers with at least one item row. 676 customers have
  payments but no items at all and are therefore not compared.

The test was verified with a mutation check: inserting one fake R$50
payment for an unflagged customer moved the count to 294, and deleting it
returned the count to 293.

This is **expected and intentionally not suppressed**. The test is
configured as `warn`, not `error`, so this documented data characteristic
is visible in every `dbt build` without blocking CI. If the number moves
between runs, that's the signal worth investigating - not the existing
293.

`active_customers` (`fct_revenue_monthly`) does not filter on
`order_status`, so a canceled order still counts a customer as active in
that month. This mirrors Olist's raw order_items grain (no status
filtering happens anywhere in this project's revenue calculation either -
see [revenue definition](#key-design-decisions)) and keeps the "active"
and "revenue" definitions consistent with each other. A status-filtered
variant would be a legitimate second metric, not a fix - see docs/overview.md.

## dbt docs

Generate and browse the interactive docs site (models, columns, tests,
sources, exposures, and the full DAG):

```bash
dbt docs generate
dbt docs serve --port 8081
```

## BI consumption

The `marts` schema is the only layer a BI tool should connect to. Each mart
answers one business question at one documented grain, so a dashboard needs
no modeling logic of its own.

The consumer is a four-page Power BI report, **Olist E-Commerce
Analytics**, built in the Power BI service on six of the marts. It is
declared as a dbt exposure in
[`models/marts/_exposures.yml`](models/marts/_exposures.yml), so the marts
it depends on show up in the lineage graph and a breaking change to any of
them is visible before it reaches a report.

| Revenue (`mart_revenue_growth`) | Customers (`mart_customer_rfm`) |
|---|---|
| ![Revenue page](docs/images/dashboard_revenue.jpg) | ![Customers page](docs/images/dashboard_customers.jpg) |
| **Retention** (`mart_cohort_retention`, `mart_order_gaps`) | **Products** (`mart_product_pareto`, `mart_product_rank_by_category`) |
| ![Retention page](docs/images/dashboard_retention.jpg) | ![Products page](docs/images/dashboard_products.jpg) |

Every headline number on the report reconciles to the marts: R$15,843,387
revenue through August 2018, 95,420 customers of whom 2,913 ordered more
than once, a 29-day median gap between repeat orders (p90 242 days), and
9,252 class-A products carrying 80% of revenue.

The report holds no modeling logic: each page reads one mart at its
documented grain, with no relationships between tables, and the only
measures are counts, averages and number formatting. Because the Power BI
service can't reach a local Postgres, the report is loaded from an export
of the `marts` schema rather than a live connection; against a hosted
warehouse it would use the native connector.

## Lessons learned

- **A source's grain quirks can silently break a KPI even when every dbt
  test passes.** Olist's `customer_id` being order-scoped (not
  person-scoped) wouldn't have failed `unique`/`not_null` tests if
  `dim_customers` had been built on it directly — the numbers would just
  have been meaningless (`lifetime_orders = 1` for everyone). Knowing the
  source data mattered more than any generic test here.
- **`dbt seed` and bulk raw-data loading are different jobs.** Letting
  dbt's default `seed-paths` auto-discover the raw CSV cache turned a
  ~2 second `dbt build` into ~200+ seconds, loading tables (like a
  1M-row geolocation extract) that no model even used. Bulk-loading real
  extracts belongs in the warehouse layer (Postgres `COPY`), consumed via
  `dbt source()`; `dbt seed` is for small, static reference data.
- **Pin dbt versions explicitly.** `pip install dbt-postgres` alone
  resolved to a `dbt-core` 2.0 alpha ("Fusion") that doesn't support the
  Postgres adapter yet, and separately to a 1.12 beta with unrelated
  Python 3.14 compatibility issues. Pinning `dbt-core`/`dbt-postgres` to
  `<1.9` (the last fully-stable classic-engine line as of this project)
  avoided both.
- **A single revenue macro is worth the indirection.** Routing every
  revenue calculation through `order_line_revenue()` meant the monthly
  rollup, customer lifetime spend, and the fact table itself can never
  drift from each other by definition, not by convention.
- **Not every test needs to pass at zero.** `customer_spend_accuracy` is
  designed to *find* real reconciliation gaps in payment data, not to
  reach zero results - documenting and warning on it beats either
  suppressing it or wrongly treating it as a bug to "fix" until it's green.

## Naming conventions

Staging models are named `stg_<entity>` (e.g. `stg_customers`) rather than
`stg_<source>__<entity>`. dbt Labs' convention adds the source prefix to
disambiguate when a warehouse ingests the same entity from multiple
systems; this project has exactly one source (Olist), so the prefix would
add noise without disambiguating anything. Revisit if a second source is
ever added.
