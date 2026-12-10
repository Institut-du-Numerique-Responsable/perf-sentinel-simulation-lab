-- Run by H2 itself on connect (INIT=RUNSCRIPT), so the seed emits no JDBC span.
CREATE TABLE IF NOT EXISTS orders (id VARCHAR(16) PRIMARY KEY, status VARCHAR(16));
MERGE INTO orders KEY (id) VALUES ('order-0','new'),('order-1','new'),('order-2','new'),
  ('order-3','new'),('order-4','new'),('order-5','new');
