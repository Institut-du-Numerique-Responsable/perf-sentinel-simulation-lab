-- Run by H2 itself on connect (INIT=RUNSCRIPT), so the seed emits no JDBC span.
CREATE TABLE IF NOT EXISTS author (id INT PRIMARY KEY, name VARCHAR(64));
CREATE TABLE IF NOT EXISTS book (id INT PRIMARY KEY, title VARCHAR(64), author_id INT REFERENCES author(id));
MERGE INTO author KEY (id) VALUES (1,'a1'),(2,'a2'),(3,'a3'),(4,'a4'),(5,'a5'),(6,'a6');
MERGE INTO book KEY (id) VALUES (1,'b1',1),(2,'b2',1),(3,'b3',2),(4,'b4',2),(5,'b5',3),(6,'b6',3),
  (7,'b7',4),(8,'b8',4),(9,'b9',5),(10,'b10',5),(11,'b11',6),(12,'b12',6);
