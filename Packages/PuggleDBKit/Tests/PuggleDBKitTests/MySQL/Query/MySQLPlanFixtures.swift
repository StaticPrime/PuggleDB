import Foundation

/// Plans in the forms MySQL prints them, written by hand after what MySQL 8.0 and 8.4 print for a join of `orders` and
/// `customers` sorted by total, a UNION, and a derived table with a subquery; the live plan suite reads real ones.
enum MySQLPlanFixtures {
    /// `EXPLAIN FORMAT=JSON` (version 1) of the join, sorted with a filesort.
    static let joinJSON = """
        {
          "query_block": {
            "select_id": 1,
            "cost_info": {
              "query_cost": "4.75"
            },
            "ordering_operation": {
              "using_filesort": true,
              "cost_info": {
                "sort_cost": "10.00"
              },
              "nested_loop": [
                {
                  "table": {
                    "table_name": "o",
                    "access_type": "ALL",
                    "possible_keys": [
                      "idx_customer"
                    ],
                    "rows_examined_per_scan": 10,
                    "rows_produced_per_join": 10,
                    "filtered": "100.00",
                    "cost_info": {
                      "read_cost": "0.25",
                      "eval_cost": "1.00",
                      "prefix_cost": "1.25",
                      "data_read_per_join": "160"
                    },
                    "used_columns": [
                      "id",
                      "customer_id",
                      "total"
                    ],
                    "attached_condition": "(`shop`.`o`.`customer_id` is not null)"
                  }
                },
                {
                  "table": {
                    "table_name": "c",
                    "access_type": "eq_ref",
                    "possible_keys": [
                      "PRIMARY"
                    ],
                    "key": "PRIMARY",
                    "used_key_parts": [
                      "id"
                    ],
                    "key_length": "4",
                    "ref": [
                      "shop.o.customer_id"
                    ],
                    "rows_examined_per_scan": 1,
                    "rows_produced_per_join": 10,
                    "filtered": "100.00",
                    "cost_info": {
                      "read_cost": "2.50",
                      "eval_cost": "1.00",
                      "prefix_cost": "4.75",
                      "data_read_per_join": "800"
                    },
                    "used_columns": [
                      "id",
                      "name"
                    ]
                  }
                }
              ]
            }
          }
        }
        """

    /// `EXPLAIN FORMAT=JSON` (version 1) of `SELECT x FROM a UNION SELECT y FROM b`.
    static let unionJSON = """
        {
          "query_block": {
            "union_result": {
              "using_temporary_table": true,
              "table_name": "<union1,2>",
              "access_type": "ALL",
              "query_specifications": [
                {
                  "dependent": false,
                  "cacheable": true,
                  "query_block": {
                    "select_id": 1,
                    "cost_info": {"query_cost": "1.25"},
                    "table": {
                      "table_name": "a",
                      "access_type": "ALL",
                      "rows_examined_per_scan": 10,
                      "rows_produced_per_join": 10,
                      "filtered": "100.00",
                      "cost_info": {"read_cost": "0.25", "eval_cost": "1.00", "prefix_cost": "1.25", "data_read_per_join": "80"},
                      "used_columns": ["x"]
                    }
                  }
                },
                {
                  "dependent": false,
                  "cacheable": true,
                  "query_block": {
                    "select_id": 2,
                    "cost_info": {"query_cost": "0.35"},
                    "table": {
                      "table_name": "b",
                      "access_type": "index",
                      "key": "idx_y",
                      "used_key_parts": ["y"],
                      "key_length": "5",
                      "rows_examined_per_scan": 1,
                      "rows_produced_per_join": 1,
                      "filtered": "100.00",
                      "using_index": true,
                      "cost_info": {"read_cost": "0.25", "eval_cost": "0.10", "prefix_cost": "0.35", "data_read_per_join": "8"},
                      "used_columns": ["y"]
                    }
                  }
                }
              ]
            }
          }
        }
        """

    /// `EXPLAIN FORMAT=JSON` (version 1) of a derived table of grouped orders, filtered by a subquery.
    static let derivedJSON = """
        {
          "query_block": {
            "select_id": 1,
            "cost_info": {"query_cost": "3.50"},
            "table": {
              "table_name": "d",
              "access_type": "ALL",
              "rows_examined_per_scan": 2,
              "rows_produced_per_join": 2,
              "filtered": "100.00",
              "cost_info": {"read_cost": "2.50", "eval_cost": "0.20", "prefix_cost": "2.70", "data_read_per_join": "48"},
              "used_columns": ["customer_id", "n"],
              "attached_condition": "(`d`.`n` > (/* select#3 */ select avg(`shop`.`orders`.`total`) from `shop`.`orders`))",
              "attached_subqueries": [
                {
                  "dependent": false,
                  "cacheable": true,
                  "query_block": {
                    "select_id": 3,
                    "cost_info": {"query_cost": "1.25"},
                    "table": {
                      "table_name": "orders",
                      "access_type": "ALL",
                      "rows_examined_per_scan": 10,
                      "rows_produced_per_join": 10,
                      "filtered": "100.00",
                      "cost_info": {"read_cost": "0.25", "eval_cost": "1.00", "prefix_cost": "1.25", "data_read_per_join": "160"},
                      "used_columns": ["total"]
                    }
                  }
                }
              ],
              "materialized_from_subquery": {
                "using_temporary_table": true,
                "dependent": false,
                "cacheable": true,
                "query_block": {
                  "select_id": 2,
                  "cost_info": {"query_cost": "1.25"},
                  "grouping_operation": {
                    "using_temporary_table": true,
                    "using_filesort": false,
                    "table": {
                      "table_name": "orders",
                      "access_type": "ALL",
                      "possible_keys": ["idx_customer"],
                      "rows_examined_per_scan": 10,
                      "rows_produced_per_join": 10,
                      "filtered": "100.00",
                      "cost_info": {"read_cost": "0.25", "eval_cost": "1.00", "prefix_cost": "1.25", "data_read_per_join": "160"},
                      "used_columns": ["id", "customer_id"]
                    }
                  }
                }
              }
            }
          }
        }
        """

    /// `EXPLAIN FORMAT=JSON` (version 1) of `UPDATE orders SET total = 0 WHERE id < 5`.
    static let updateJSON = """
        {
          "query_block": {
            "select_id": 1,
            "table": {
              "update": true,
              "table_name": "orders",
              "access_type": "range",
              "possible_keys": ["PRIMARY"],
              "key": "PRIMARY",
              "used_key_parts": ["id"],
              "key_length": "4",
              "rows_examined_per_scan": 4,
              "filtered": "100.00",
              "attached_condition": "(`shop`.`orders`.`id` < 5)"
            }
          }
        }
        """

    /// `EXPLAIN FORMAT=JSON` (version 1) of `SELECT 1`.
    static let noTablesJSON = """
        {
          "query_block": {
            "select_id": 1,
            "message": "No tables used"
          }
        }
        """

    /// `EXPLAIN FORMAT=TREE` of the join.
    static let joinTree = """
        -> Sort: o.total DESC
            -> Stream results  (cost=4.75 rows=10)
                -> Nested loop inner join  (cost=4.75 rows=10)
                    -> Filter: (o.customer_id is not null)  (cost=1.25 rows=10)
                        -> Table scan on o  (cost=1.25 rows=10)
                    -> Single-row index lookup on c using PRIMARY (id=o.customer_id)  (cost=0.25 rows=1)
        """

    /// `EXPLAIN ANALYZE` of the join.
    static let joinAnalyze = """
        -> Sort: o.total DESC  (actual time=0.126..0.128 rows=10 loops=1)
            -> Stream results  (cost=4.75 rows=10) (actual time=0.040..0.110 rows=10 loops=1)
                -> Nested loop inner join  (cost=4.75 rows=10) (actual time=0.037..0.102 rows=10 loops=1)
                    -> Filter: (o.customer_id is not null)  (cost=1.25 rows=10) (actual time=0.025..0.040 rows=10 loops=1)
                        -> Table scan on o  (cost=1.25 rows=10) (actual time=0.024..0.036 rows=10 loops=1)
                    -> Single-row index lookup on c using PRIMARY (id=o.customer_id)  (cost=0.25 rows=1) (actual time=0.005..0.005 rows=1 loops=10)
        """

    /// `EXPLAIN ANALYZE` with steps that never ran, an index range scan with an index condition, a hash join without a
    /// condition, and a temporary table.
    static let analyzeShapes = """
        -> Table scan on <temporary>  (actual time=0.300..0.302 rows=3 loops=1)
            -> Aggregate using temporary table  (actual time=0.298..0.298 rows=3 loops=1)
                -> Inner hash join (no condition)  (cost=3.50 rows=20) (actual time=0.100..0.200 rows=20 loops=1)
                    -> Index range scan on o using idx_total over (5 < total), with index condition: (o.total > 5)  (cost=1.01 rows=2) (actual time=0.020..0.030 rows=2 loops=1)
                    -> Hash
                        -> Covering index scan on c using idx_name  (cost=1.25 rows=10) (actual time=0.010..0.050 rows=10 loops=1)
                -> Select #2 (subquery in condition; run only once)
                    -> Zero rows (Impossible WHERE)  (cost=0..0 rows=0) (never executed)
        """

    /// `EXPLAIN FORMAT=JSON` in version 2 as MySQL 9.7 and 26.10 write it, the steps under `query_plan` (9.7.4’s own
    /// output for the live plan suite’s join).
    static let joinJSONV2Nested = """
        {
          "query": "/* select#1 */ select `o`.`id` AS `id`,`c`.`name` AS `name` from `shop`.`orders` `o` join `shop`.`customers` `c` where ((`c`.`id` = `o`.`customer_id`) and (`o`.`total` > 15.00)) order by `o`.`note`",
          "query_plan": {
            "inputs": [
              {
                "inputs": [
                  {
                    "inputs": [
                      {
                        "alias": "o",
                        "operation": "Table scan on o",
                        "table_name": "orders",
                        "access_type": "table",
                        "schema_name": "shop",
                        "used_columns": ["id", "customer_id", "total", "note"],
                        "estimated_rows": 6.0,
                        "estimated_total_cost": 0.85
                      }
                    ],
                    "condition": "(o.total > 15.00)",
                    "operation": "Filter: (o.total > 15.00)",
                    "access_type": "filter",
                    "estimated_rows": 6.0,
                    "filter_columns": ["o.total"],
                    "estimated_total_cost": 0.85
                  }
                ],
                "operation": "Sort: o.note",
                "access_type": "sort",
                "sort_fields": ["o.note"],
                "estimated_rows": 6.0,
                "estimated_total_cost": 0.85
              },
              {
                "alias": "c",
                "covering": false,
                "operation": "Single-row index lookup on c using PRIMARY (id = o.customer_id)",
                "index_name": "PRIMARY",
                "table_name": "customers",
                "access_type": "index",
                "key_columns": ["id"],
                "schema_name": "shop",
                "used_columns": ["id", "name"],
                "estimated_rows": 1.0,
                "lookup_condition": "id = o.customer_id",
                "index_access_type": "index_lookup",
                "lookup_references": ["shop.o.customer_id"],
                "estimated_total_cost": 0.30000500132991265
              }
            ],
            "join_type": "inner join",
            "operation": "Nested loop inner join",
            "access_type": "join",
            "estimated_rows": 6.0,
            "join_algorithm": "nested_loop",
            "estimated_total_cost": 1.9499499917030336
          },
          "query_type": "select",
          "json_schema_version": "2.0"
        }
        """

    /// `EXPLAIN FORMAT=JSON` in version 2 (MySQL 8.4) of the join.
    static let joinJSONV2 = """
        {
          "query": "/* select#1 */ select `shop`.`o`.`id` AS `id`,`shop`.`c`.`name` AS `name` from `shop`.`orders` `o` join `shop`.`customers` `c` where (`shop`.`c`.`id` = `shop`.`o`.`customer_id`) order by `shop`.`o`.`total` desc",
          "inputs": [
            {
              "inputs": [
                {
                  "inputs": [
                    {
                      "operation": "Table scan on o",
                      "table_name": "orders",
                      "access_type": "table",
                      "alias": "o",
                      "schema_name": "shop",
                      "used_columns": ["id", "customer_id", "total"],
                      "estimated_rows": 10.0,
                      "estimated_total_cost": 1.25
                    }
                  ],
                  "condition": "(o.customer_id is not null)",
                  "operation": "Filter: (o.customer_id is not null)",
                  "access_type": "filter",
                  "estimated_rows": 10.0,
                  "estimated_total_cost": 1.25
                },
                {
                  "alias": "c",
                  "covering": false,
                  "operation": "Single-row index lookup on c using PRIMARY (id = o.customer_id)",
                  "index_name": "PRIMARY",
                  "table_name": "customers",
                  "access_type": "index",
                  "key_columns": ["id"],
                  "schema_name": "shop",
                  "used_columns": ["id", "name"],
                  "estimated_rows": 1.0,
                  "lookup_condition": "id = o.customer_id",
                  "index_access_type": "index_lookup",
                  "estimated_total_cost": 0.25
                }
              ],
              "join_type": "inner join",
              "operation": "Nested loop inner join",
              "access_type": "join",
              "estimated_rows": 10.0,
              "join_algorithm": "nested_loop",
              "estimated_total_cost": 4.75
            }
          ],
          "operation": "Sort: o.total DESC",
          "access_type": "sort",
          "sort_fields": ["o.total DESC"],
          "estimated_rows": 10.0,
          "estimated_total_cost": 4.75,
          "query_type": "select",
          "json_schema_version": "2.0"
        }
        """

    /// The traditional EXPLAIN of the join.
    static let joinTableColumns = ["id", "select_type", "table", "partitions", "type", "possible_keys", "key", "key_len", "ref", "rows", "filtered", "Extra"]
    static let joinTableRows: [[String?]] = [
        ["1", "SIMPLE", "o", nil, "ALL", "idx_customer", nil, nil, nil, "10", "100.00", "Using where; Using filesort"],
        ["1", "SIMPLE", "c", nil, "eq_ref", "PRIMARY", "PRIMARY", "4", "shop.o.customer_id", "1", "100.00", nil],
    ]

    /// The note SHOW WARNINGS gives after an EXPLAIN: the query as the optimizer rewrote it.
    static let rewrittenNote: [String?] = ["Note", "1003", "/* select#1 */ select `shop`.`o`.`id` AS `id` from `shop`.`orders` `o`"]
}
