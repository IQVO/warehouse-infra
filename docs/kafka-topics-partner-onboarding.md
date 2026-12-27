# Kafka topic of partner-onboarding: pre-create before the first sync

The fleet norm is that a topic is auto-created by the first writer (`terraform/10-platform/kafka.tf` has no topic
resources; the broker's `num.partitions=8` / replication factor 1 apply). A kafka-go **group consumer started before its
topic exists is never handed the partition**, so create this one, idempotently, **before** applying partner-onboarding
and before rolling out the seller-inbound and vendor-connectivity releases that consume it. The two consumers wait for
the topic and keep serving while it is missing.

| Topic | Written by | Read by (group) |
|---|---|---|
| `retailnetwork.partner-onboarding.events` | partner-onboarding (relay) | seller-inbound (`seller-inbound-application`), vendor-connectivity (`vendor-connectivity-application`) |

The `.dlq` topic is created on the first dead letter and needs nothing.

## Pre-create (run once, safe to repeat)

```bash
KCTX=k3s-multipass; NS=warehouse-systems
kubectl --context "$KCTX" -n "$NS" exec kafka-controller-0 -c kafka -- env KAFKA_HEAP_OPTS="-Xmx128m" \
  kafka-topics.sh --bootstrap-server localhost:9092 --create --if-not-exists \
  --topic retailnetwork.partner-onboarding.events --partitions 8 --replication-factor 1
```
