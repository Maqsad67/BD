def ppf_postings(df,source_cgl="xxxxxxxxxxx",transfer_cgl="yyyyyyyyyyy",other_branch="aaaaa"):
    base_df = (
        df
        .filter(
            (F.col("CGL") == source_cgl) &
            (F.col("BRANCH_CODE") != other_branch) &
            ((F.col("DEBIT_AMOUNT") != 0) | (F.col("CREDIT_AMOUNT") != 0))& ((F.col("DEBIT_AMOUNT") + F.col("CREDIT_AMOUNT")) != 0)
        )
        .select(
            "BATCH_ID",
            "JOURNAL_ID",
            "BRANCH_CODE",
            "CURRENCY",
            "CGL",
            "NARRATION",
            "TRANSACTION_COUNT",
            "SOURCE_FLAG",            
            (F.col("DEBIT_AMOUNT") + F.col("CREDIT_AMOUNT")).alias("NET")
        )
    )
    generated_df = base_df.select(
   F.explode(F.array(
      
       F.struct(
           F.col("BATCH_ID"),
           F.col("JOURNAL_ID"),
           F.lit("PPF TFR TO GAD").alias("NARRATION"),
           F.lit(1).alias("TRANSACTION_COUNT"),
           F.col("SOURCE_FLAG"),
           F.col("BRANCH_CODE"),
           F.col("CURRENCY"),
           F.col("CGL"),
           (-F.least(F.col("NET"), F.lit(0))).alias("DEBIT_AMOUNT"),  # if NET<=0
           (-F.greatest(F.col("NET"), F.lit(0))).alias("CREDIT_AMOUNT")  # if NET>0
       ),
       
       F.struct(
           F.col("BATCH_ID"),
           F.col("JOURNAL_ID"),
           F.lit("PPF TFR TO GAD").alias("NARRATION"),
           F.lit(1).alias("TRANSACTION_COUNT"),
           F.col("SOURCE_FLAG"),
           F.col("BRANCH_CODE"),
           F.col("CURRENCY"),
           F.lit(transfer_cgl).alias("CGL"),
           F.greatest(F.col("NET"), F.lit(0)).alias("DEBIT_AMOUNT"),  # if NET>0
           F.least(F.col("NET"), F.lit(0)).alias("CREDIT_AMOUNT")    # if NET<=0
       ),
       
       F.struct(
           F.col("BATCH_ID"),
           F.col("JOURNAL_ID"),
           F.lit("PPF TFR TO GAD").alias("NARRATION"),
           F.lit(1).alias("TRANSACTION_COUNT"),
           F.col("SOURCE_FLAG"),
           F.lit(other_branch).alias("BRANCH_CODE"),
           F.col("CURRENCY"),
           F.lit(transfer_cgl).alias("CGL"),
           (-F.least(F.col("NET"), F.lit(0))).alias("DEBIT_AMOUNT"),
           (-F.greatest(F.col("NET"), F.lit(0))).alias("CREDIT_AMOUNT")
       ),
      
       F.struct(
           F.col("BATCH_ID"),
           F.col("JOURNAL_ID"),
           F.lit("PPF TFR TO GAD").alias("NARRATION"),
           F.lit(1).alias("TRANSACTION_COUNT"),
           F.col("SOURCE_FLAG"),
           F.lit(other_branch).alias("BRANCH_CODE"),
           F.col("CURRENCY"),
           F.col("CGL"),
           F.greatest(F.col("NET"), F.lit(0)).alias("DEBIT_AMOUNT"),
           F.least(F.col("NET"), F.lit(0)).alias("CREDIT_AMOUNT")
       ))).alias("r")).select("r.*")
    generated_df=generated_df.groupBy("BRANCH_CODE", "CURRENCY", "CGL").agg(
            F.sum("DEBIT_AMOUNT").alias("DEBIT_AMOUNT"),
            F.sum("CREDIT_AMOUNT").alias("CREDIT_AMOUNT"),
            F.sum("TRANSACTION_COUNT").alias("TRANSACTION_COUNT"),
            F.first("NARRATION").alias("NARRATION"),         
            F.first("SOURCE_FLAG").alias("SOURCE_FLAG"),      
            F.first("BATCH_ID").alias("BATCH_ID"),
            F.first("JOURNAL_ID").alias("JOURNAL_ID"),
        ).select("BRANCH_CODE", "CURRENCY", "CGL","DEBIT_AMOUNT","CREDIT_AMOUNT","BATCH_ID","JOURNAL_ID","NARRATION","TRANSACTION_COUNT","SOURCE_FLAG")
    # Union + aggregate (final 2N + 2 rows)
    final_df = (
        df.unionByName(generated_df)
    )

    return final_df



create or replace PROCEDURE generate_ppf_transactions (
   p_batch_id    IN NUMBER,
   p_target_date IN DATE
)
AS
   -- =====================================================
   -- PPF constants
   -- Change these in one place if business rules change
   -- =====================================================
   v_journal_prefix VARCHAR2(50);
   v_source_flag      VARCHAR2(1)  := 'A';
   v_narration        VARCHAR2(100) := 'PPF TFR TO GAD';
   v_source_cgl       VARCHAR2(10) := 'xxxxxxxxxxx';
   v_transfer_cgl     VARCHAR2(10) := 'yyyyyyyyyyy';
   v_destination_cgl  VARCHAR2(10) := 'xxxxxxxxxxx';
   v_other_branch     VARCHAR2(5)  := 'aaaaa';
BEGIN

    v_journal_prefix := get_next_journal_id();
   INSERT INTO gl_prior_adjustment_transactions
   (
       batch_id,
       journal_id,
       transaction_date,
       branch_code,
       currency,
       cgl,
       narration,
       debit_amount,
       credit_amount,
       transaction_count,
       source_flag
   )
   WITH ppf_base AS
   (
       SELECT
           v.req_id,
           v.batch_id,
           v.req_branch_code AS branch_code,
           v.req_currency    AS currency,
           v.req_cgl         AS cgl,
           v.req_amount,
           CASE
               WHEN v.req_amount < 0
               THEN v.req_amount
               ELSE 0
           END AS debit_amount,
           CASE
               WHEN v.req_amount > 0
               THEN v.req_amount
               ELSE 0
           END AS credit_amount
       FROM voucher_posting_data v
       WHERE v.batch_id = p_batch_id
         AND v.req_cgl = v_source_cgl
         AND v.req_branch_code <> v_other_branch
   ),
ppf_eligible AS
(
   SELECT
       batch_id,
       branch_code,
       currency,
       cgl,
       SUM(credit_amount + debit_amount) AS net
   FROM ppf_base
   GROUP BY
       batch_id,
       branch_code,
       currency,
       cgl
   HAVING SUM(credit_amount + debit_amount) <> 0
),
  ppf_transactions as (

     -- =====================================================
   -- TXN 1: Source CGL at original branch
   -- =====================================================
   SELECT
       batch_id,
       branch_code,
       currency,
       cgl,
       v_narration,
       -GREATEST(net, 0) as debit_amount,
       -LEAST(net, 0) as credit_amount,
       1,
       v_source_flag
   FROM ppf_eligible
   UNION ALL
   -- =====================================================
   -- TXN 2: Transfer CGL at original branch
   -- =====================================================
   SELECT
       batch_id,
       branch_code,
       currency,
       v_transfer_cgl,
       v_narration,
       LEAST(net, 0) as debit_amount,
       GREATEST(net, 0) as credit_amount,
       1,
       v_source_flag
   FROM ppf_eligible
   UNION ALL
   -- =====================================================
   -- TXN 3: Transfer CGL at other branch
   -- =====================================================
   SELECT
       batch_id,
       v_other_branch,
       currency,
       v_transfer_cgl,
       v_narration,
       sum(-GREATEST(net, 0)) as debit_amount,
       sum(-LEAST(net, 0)) as credit_amount,
       1,
       v_source_flag
   FROM ppf_eligible
   group by batch_id,currency
   UNION ALL
   -- =====================================================
   -- TXN 4: Destination CGL at other branch
   -- =====================================================
   SELECT
       batch_id,
       v_other_branch,
       currency,
       v_destination_cgl,
       v_narration,
       sum(LEAST(net, 0)) as debit_amount,
       sum(GREATEST(net, 0)) as credit_amount,
       1,
       v_source_flag
   FROM ppf_eligible
   group by batch_id,currency

  )

   select batch_id,
            v_journal_prefix || '-' || ROW_NUMBER() OVER (ORDER BY branch_code), 
            p_target_date,
            branch_code,
            currency,
            cgl,
            'PPF TO GAD' as narration,
            debit_amount,
            credit_amount,
            1,
            'A' from ppf_transactions;





EXCEPTION
   WHEN OTHERS THEN
       RAISE;
END generate_ppf_transactions;    
