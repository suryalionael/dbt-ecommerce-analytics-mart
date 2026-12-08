{#
    Reconciliation check: dim_customers.lifetime_spend (built from order-item
    price + freight_value) is compared against what the customer actually
    paid, per olist_order_payments. Unlike order_revenue_consistency, these
    two come from independent sources and are NOT expected to match exactly
    in real Olist data.

    Threshold: a customer is flagged when the gap is larger than 5% of
    their item-based spend, with a R$1 floor so small-basket rounding does
    not trigger it.

    Baseline: 293 customers flagged, R$23,731.18 total gap. Two causes:

      1. Payments recorded against orders that have no item rows (canceled
         or unavailable orders). 83 customers, ~87% of the gap in value.
         lifetime_spend cannot see these orders, so the customer looks
         over-paid by exactly the payment amount.
      2. Payment differs from price + freight on an order that does have
         items. 210 customers, ~13% of the gap. 206 of them paid in more
         than one installment, which is consistent with card installment
         interest; the data does not itemize interest, so this is an
         inference, not a proven cause.

    Known limitation: the inner join to dim_customers means customers who
    have payments but no item rows at all (676 customers) are not compared.

    Severity is warn: this is a reconciliation signal to review, not a
    broken pipeline. A change in the count is what deserves attention.
#}

{{ config(severity='warn') }}

with paid as (

    select
        orders.customer_unique_id,
        sum(payments.payment_value) as total_paid

    from {{ ref('stg_order_payments') }} as payments
    inner join {{ ref('int_orders_enriched') }} as orders
        on payments.order_id = orders.order_id
    group by orders.customer_unique_id

),

item_based as (

    select
        customer_id as customer_unique_id,
        lifetime_spend

    from {{ ref('dim_customers') }}

)

select
    item_based.customer_unique_id,
    item_based.lifetime_spend,
    paid.total_paid,
    abs(item_based.lifetime_spend - paid.total_paid) as diff

from item_based
inner join paid on item_based.customer_unique_id = paid.customer_unique_id
where abs(item_based.lifetime_spend - paid.total_paid) > greatest(item_based.lifetime_spend * 0.05, 1.00)
