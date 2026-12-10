# spring-observation-signals

A Spring Boot 4 service traced through Micrometer Observation, never through
the OTel Java agent, against the four readings Perf Sentinel 0.53.0 adds for
that emitter: the `uri` template of an outbound call (#314), the pause rule of
the N+1 window (#317), Hibernate table aliases as an ORM signal (#316), and
Spring publish and listener spans without `messaging.system` (#315).

## Why it exists

Micrometer Observation writes its own keys where the OTel agent writes the
semantic conventions, and up to 0.52.1 Perf Sentinel read them only in part:

- A RestClient span carries the template it was given in `uri`
  (`/api/users/{name}/access`). Perf Sentinel derived the template from the
  URL, which masks numeric ids but not names, so a loop over 6 user names made
  6 groups of one call and no finding at all.
- `[detection] window_duration_ms` bounded the time between the first and the
  last occurrence of a group. 16 sequential calls of about 55 ms each outlast
  the default 500 ms, so the loop read only as `chatty_service` and
  `excessive_fanout`. 0.53.0 bounds the pause between two consecutive
  occurrences instead.
- A warm Hibernate lazy-load loop through datasource-micrometer has steady
  latencies and no ORM scope (every span sits under
  `org.springframework.boot`), so it read as `redundant_sql`. 0.53.0 takes the
  Hibernate 6 table aliases (`from book b1_0`) as an ORM signal.
- `PulsarTemplate`, `RabbitTemplate` and `JmsTemplate` export PRODUCER spans
  with no `messaging.system`, and the listener CONSUMER spans have none either.
  0.52.1 dropped every publish, and named the work of a listener in a service
  of its own `unknown`.

Every Java service in the lab runs the OTel agent, so none of them emits these
shapes. This scenario is where they come from the emitter itself.

## What it asserts

| id | assertion |
|----|-----------|
| B0 | the three fixture jars build: `http` with the `otlp` and `zipkin` profiles, `messaging` |
| S1 | the HTTP capture holds 6 CLIENT spans `uri=/api/users/{name}/access` and 16 `uri=/api/slow/{id}`, none with `url.template` |
| H1 | #314: `analyze` reports one `n_plus_one_http` on `GET localhost/api/users/{name}/access`, source `/batch`, 6 occurrences, 6 distinct params, on OTLP and on Zipkin under the same signature |
| H2 | #317: `n_plus_one_http` on `GET localhost/api/slow/{id}`, 16 occurrences and 16 distinct params, on OTLP and Zipkin at the default `window_duration_ms`, while the finding's `window_ms` (first to last start) is above that window |
| H3 | #316: on OTLP the warm lazy-load loop under `/batch` is `n_plus_one_sql` with `suggested_fix.framework = java_jpa`, and no `redundant_sql` on that template |
| S2 | the messaging capture holds PRODUCER and CONSUMER spans with no `messaging.system`: Pulsar 7 and 6, Rabbit 9 and 6, JMS 6 and 6, Spring Integration 6 and 6 |
| M1 | #315 publish side: `n_plus_one_messaging` on `pulsar orders`, `rabbitmq orders-q` and `unknown orders-jms`, 6 occurrences each, and 40 events in all (22 publishes, 18 listener queries), so none from the 6 Spring Integration channel sends |
| M2 | #315, listeners in the publishing service: each listener's SQL finding keeps the publishing route `/batch`, since the listener span is a child of the publish span |
| M3 | #315, listeners in a service of their own: the consumer service's SQL findings name `pulsar persistent://public/default/orders`, `rabbitmq orders-q` and `unknown orders-jms` |
| D1 | the daemon, fed by the HTTP app directly over OTLP HTTP, reports the H1 and H2 findings with the occurrences and signatures of the batch OTLP run |

S1 and S2 guard the premise. Should a Spring release start writing
`url.template` or `messaging.system`, they fail rather than let the rest pass on
a path that no longer reaches the Micrometer keys.

Run against 0.52.1, H1, H2, H3, M1, M3 and D1 fail: no finding on the user
names (6 templates of one call each), no `n_plus_one_http` on the slow loop
(only `excessive_fanout` and `chatty_service`), `redundant_sql` on the warm lazy
loads, no messaging event at all (18 events, the listener queries alone), and
`unknown` as the consumer service's entry point. B0, S1, S2 and M2 pass:
0.52.1 already walked from a listener's SQL up to `/batch` inside one service.

## The fixture

`fixtures/http/` is one Spring Boot 4.1.1 application with Spring Data JPA on
in-memory H2, JDBC traced by datasource-micrometer 2.3.0. On startup it calls
itself through the JDK client, which is not observed, so each trace root is an
inbound SERVER span. `GET /warmup` runs the lazy-load loop once in a trace of
its own, so the loop inside `/batch` runs warm: a warm-up with observations
off left the first traced query about 3 times slower, which is enough timing
variance to flip the verdict. `GET /batch` then calls, through the
auto-configured `RestClient`, 6 x `/api/users/{name}/access` (alice to frank),
3 x `/api/items/{id}`, 2 calls built from a `URI` (`uri=none`), one unmapped
path, one redirect, 16 x `/api/slow/{id}` (the endpoint sleeps 50 ms), and
`findAll()` on 6 authors whose books it touches: 1 + 6 Hibernate SELECTs. The
app then exits, which flushes the exporter. The Maven profile picks the
bridge: `otlp` (default) adds `spring-boot-starter-opentelemetry`, `zipkin`
adds `spring-boot-starter-zipkin`.

`fixtures/messaging/` is a second Spring Boot 4.1.1 application. `/batch`
publishes 6 + 1 Pulsar messages (`orders`, then a fully qualified topic), 6 + 3
Rabbit ones (the default exchange to `orders-q`, then a named exchange), 6 JMS
ones to `orders-jms` on an embedded Artemis, and 6 sends on an in-memory Spring
Integration channel. Three listeners consume `orders`, `orders-q` and
`orders-jms`, each running its own SQL statement per message on H2, so each
listener gets a finding of its own. Pulsar and RabbitMQ run in throwaway
containers.

The messaging app runs twice. First as one service that publishes and listens:
the listener spans join the publishing trace under the publish spans (M2).
Then as two instances in the same capture: `orders-consumer`
(`--lab.publish=false`) starts first and opens a TCP acceptor on its embedded
Artemis (`--lab.artemis-port`), and `orders-publisher` (`--lab.listen=false`)
connects to it in native mode. The trace context still crosses the broker, so
the consumer spans have a remote parent in the publisher's service, and M3
reads the consumer service's findings.

`census.py` holds the parsers the assertions share, and `zipkin-sink.py` is the
minimal Zipkin collector of `micrometer-http-client`. Nothing captured is
committed: every trace file is written at run time under
`/tmp/spring-observation-signals`, which also keeps the Artemis message ids
(their UUID node field is a local MAC address) out of the repository.

## Run

```bash
cargo build --release   # in the perf-sentinel checkout
make verify-spring-observation-signals
```

Needs the local release binary, JDK 25, Maven, python3 and Docker
(`apachepulsar/pulsar:4.2.5` and `rabbitmq:4.4.1-alpine`, removed at the end).
No cluster. Around a minute once Maven has its dependencies and the images are
pulled.

`PERF_SENTINEL_LOCAL_BIN` points at another binary, which is how the 0.52.1
control above runs. `PULSAR_IMAGE` and `RABBIT_IMAGE` override the broker
images. Pulsar's 6650 and RabbitMQ's 5672 are mapped 1:1 on 127.0.0.1, since
Pulsar standalone advertises `localhost:6650`. `PULSAR_ADMIN` (18080),
`CAPTURE_GRPC` and `CAPTURE_HTTP` (15617, 15618), `ZIPKIN_PORT` (19611),
`DAEMON_HTTP` and `DAEMON_GRPC` (15620, 15621) and `ARTEMIS_PORT` (61626) move
the other ports.

## Watch out

**The lazy-load verdict depends on the warm-up.** Without `/warmup`, the first
query of the `/batch` loop opens the work cold and is 3 to 8 times slower, so
0.52.1 already reports `n_plus_one_sql` on timing variance alone, and H3 would
pass on the old binary. `--lab.warmup=false` reproduces that cold run.

**The listener SQL type varies, its endpoint does not.** The first query of
each listener opens the Hikari pool, so whether a listener group reads as
`n_plus_one_sql` or `redundant_sql` depends on timing. M2 and M3 read the
source endpoint of any SQL finding on the three listener statements.

**A listener in the publishing service keeps the publishing route.** The
consumer naming of 0.53.0 applies only when no route and no application frame
names the work. M2 checks that it did not take over `/batch`.
