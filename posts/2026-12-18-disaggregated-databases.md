---
title: Disaggregated Databases 
og-description: A walkthrough of what, why and how you should disaggregate your databases. 
tags: databases, distributed systems, big data 
---

In recent years if you're working around Data Engineering you may have heard the term "Disaggregated Database" mentioned, a good entry point is the 2023 SIGMOD paper [Disaggregated Database Systems](https://dl.acm.org/doi/10.1145/3555041.3589403) which covers the initial landscape in 2023.

The core arguments are that:

* Most storage ends up being network access, so we should design for minimal data movement
* Sharing resources allows for better utilisation, lower cost and better crash recovery

In an ideal world, a "real" cloud database would allow us to share and expand/reduce any of these 3 axes, Storage, Compute and Memory. 

```mermaid
mindmap
  root((Database))
    Storage
    Compute
    Memory
```

# What?

It's been a few years since the paper, where are we actually at in industry?

## Storage

This is the most mature of the 3, a lot of databases are now standardising on pushing to S3-compatible object storage as much as possible, and we've got a good selection of databases built around this paradigm.

Services like Apache Drill, Trino or DuckDB all have pretty mature remote-parquet query paths, and will use Iceberg-compatible catalogues to discover tables and agree on transaction ordering.

Similarly the original paper talked about Intel Optane and other byte-addressable persistent memory, which are unfortunately all dead and no longer available in commercial offerings.

## Compute

This is pretty standard once you're using something like kubernetes with scaling deployments, it's pretty normal to scale up your number of query nodes based on number of queries, or usage.

This allows you to throw more cores at a problem on-demand, then scale back down as soon as you're done.

Similarly, one-off jobs through Airflow or alternative job scheduling systems are expected to spawn a job, run and exit.

## Memory

This was the weakest of the 3 original claims, Compute Express Link (CXL) is an open standard for adding extra memory at the rack level which is still rare and only available in Alibaba Cloud so far, being more accessible if you run your own bare metal.

There's been some progress around PolarDB using CXL but it hasn't reached most people yet.

We could view this as disaggregated _caching_, which is more available in commercial clouds, either as Redis, Memcached, etc. or enabling SSD write/read caches on Object Storage.

# Why?

## Medallion Architecture

From a Data Engineering point of view, we've got the Medallion Architecture:

| Level  | Description  | Usual Placement |
| ------ | -----------  | --------------- | 
| Bronze | Raw Events / Records   | Append-only tables, fed by event sourcing or batched imports | 
| Silver | Cleaned Data | Columnar storage or lakehouse like BigQuery, Iceberg, Snowflake, Delta Lake, etc. |
| Gold   | Aggregated / Indexed Data | Curated tables in BigQuery, Aurora, Iceberg, Pinot, Druid maybe Postgres/MySQL |

If you think about this from a relatively modern database standpoint, like Druid or Pinot:

```mermaid
flowchart LR
    R[(Raw)]
    S31[(Silver Table)]
    subgraph Gold [Gold]
        S32[(Gold Table)]
        G1[Server 1]
        G2[Server 2]
        G3[Server 3]
    end
    R --> S31
    S31 --> S32
    S32 --> G1
    S32 --> G2
    S32 --> G3
```

You can see that we end up with multiple servers which have copies of the gold table on, so we can serve them quickly.

This is a case of having our Compute, Storage and Memory tied together with each server we rent.

## Case Study: Apache Pinot

Apache Pinot is a distributed OLAP (analytics) database, and is the one I've contributed to and worked with the most recently.

It's already split up into a few components that can individually scale:

| Component | Purpose |
| - | - |
| Controller | Holds Table metadata |
| Broker | Routes queries |
| Server | Holds hot data and runs subqueries sent by Brokers |
| Minions | Pool of compute nodes to run ingestion/maintenance jobs |

In this case we've got partial disaggregation, we can scale our controllers, brokers, servers and minions separately, however...

Apache Pinot keeps something called the Deep Store, usually in Object Storage. When a Server starts up it will check with the Controller to see which table sections have been allocated to it, and it will then load this data from Object Storage so it can hold a hot copy on disk and in memory.

This process of bringing up a new Pinot node can actually take multiple hours, and is the most dangerous part of the system, a failure 3 hours in may stop us successfully scaling out.

The commercial company which supports Pinot does have closed-source plugins to help you run Servers without local storage, which will serve directly from Object Storage, with only indexes held locally, however in my experience the performance of these is still not great, and you need a whole second Deep Store to enable this, as the standard compression on the main Deep Store does not allow for ranged reads to work.

The Pinot setup does give us separated concerns but the Servers are still a big chunk of Compute/Storage/Memory which may be sitting idle, and are not trivial to scale down/up.

# How?

So in the age of cloud-first engineering, what might our ideal database look like?

## Software-Level Disaggregation

So, if we wanted to split up the sections of our software to _also_ allow them to scale independently, we might end up with something like this:

```mermaid
flowchart LR
    R[(Raw)]
    DB[(Core Database)]
    Ingestion[Ingestion]
    R --> Ingestion --> DB
    Indexing[Indexing/Maintenance]
    DB --> Indexing --> DB
    Query[Query]
    DB --> Query
```

We'd need some kind of central Database which the components all talk to, but we could actually scale the rest of these fully independently.

Ingestion would only need to run on a schedule, or scale based on volume that's coming in.

Indexing/Maintenance would be purely schedule based.

Query would scale based on how much users are querying our system.

This is actually quite similar to the Pinot model of Minion vs Broker vs Controller, but we can go a bit further.

## Iceberg as a Glue Layer

You may have noticed that we can actually just slap `Iceberg` into the middle of our diagram and we're already in a pretty good place.

Iceberg gives us a central metadata catalogue and the ability to commit to tables and have everyone move to the new version.

## Parquet - How our data is laid out

We can actually serve multiple formats from Iceberg, including newer ones like Vortex, but I'll cover Parquet here as it covers the important sections.

A parquet file is laid out like this:

```mermaid
flowchart TB
    subgraph RG0["Row Group 0"]
        C0A["user_id"]
        C0B["country"]
    end

    subgraph RG1["Row Group 1"]
        C1A["user_id"]
        C1B["country"]
    end

    subgraph Footer["Footer"]
        SCHEMA["Schema"]
        STATS["Min/max per column, per row group"]
        LEN["Footer length + PAR1"]
    end

    C0A ~~~ C0B ~~~ C1A ~~~ C1B ~~~ SCHEMA ~~~ STATS ~~~ LEN

    style RG0 fill:#dbeafe,stroke:#2563eb,stroke-width:2px,color:#1e293b
    style RG1 fill:#dbeafe,stroke:#2563eb,stroke-width:2px,color:#1e293b
    style Footer fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#1e293b
```

The interesting part of Parquet is that a reader will read the file from the bottom up, reading the footer to check the layout of columns, and the row group metadata to see the offsets and min/max per column.

This allows us to sort/cluster our data so that each row group only has subsections of time, country, user_id, allowing the reader to know exactly which groups to read and reduce network traffic.

The footer can also point to extra bloom filters stored within the parquet file, allowing for filter pushdown which skips row groups with equality checks.

## Serving Directly from Iceberg?

The interesting thing we can do with this model is to serve directly from Iceberg at the Query layer.

The Iceberg metadata includes the stats for max/min value of each column per-file, allowing us to skip entire files.

Once we've enabled both the Iceberg and Row Group filter pushdowns this actually makes our reader very efficient, fast enough for many workloads, especially with footer caching enabled.

## Materialised Views

There's an [upcoming standard](https://github.com/apache/iceberg/pull/11041) for managing Materialised Views in Iceberg too, so we could extend our hypothetical Maintenance jobs to also calculate Materialised Views, including roll ups of metrics, which even further drives down our latency.

### Sketches

When rolling up a Materialised View, we should ideally have a way to merge metrics together, in simple tables this will just be addition, for example adding together spend.

Once these get more complex such as having a Count Distinct or Percentile metric, we start reaching for data sketches, which is where this approach really starts showing results.

Having sketch metrics which are mergeable allows us to compute complex metrics at MV creation time, and serve them quickly.

## A Danger: Multi-Writer

Currently Iceberg does not allow two writers to edit the same table at the same time, the second will fail and will need to redo its work on top of the new commit.

As long as the conflicted write is just an append, this can be cheap to rebase and commit, but this becomes painful and requires reconciliation if it includes upserts or deletes.

Some mitigations include:

* Separating ingestion jobs onto their own tables
* Only running compaction jobs on old data that is no longer being touched
* Ensuring that views all live in their own tables rather than editing in place

## SSD Caches for Object Storage?

Another interesting option is that both AWS and GCP are starting to offer SSD caches you can put in front of buckets.

GCP has Rapid Cache which is an option you can enable for any bucket which adds a zonal read cache to it, it can either be set up in read-populating or write-populating modes, improving latency by up to 70%.

AWS requires a little bit more manual work with their Express One Zone bucket type, but can be set up using step functions and lambda to keep hot data in.

The interesting thing here is that both are zonal, while traditional Object Storage is multi-zone or multi-region, these new faster tiers give you extra speed if you are willing to be zone-specific.

## Emerging Rust Data Engineering Stack

Rust has a rapidly evolving Data Engineering stack, including `Polars` which allows us to write very efficient ingestion/maintenance jobs, and `Apache DataFusion` which gives us a full pluggable query engine which can support both iceberg and parquet filter pushdown.

This makes it a particularly interesting option for writing our database components, allowing us to efficiently manage memory and fully allocate work across cores.

Moving hot code that should perform the maximum level of data processing per second out of the JVM into Rust can give us very noticeable speedups.

## Wrap Up

This design gives us multiple levels of scalability:

* Storage lives in Object Storage, managed by Iceberg
* Compute is stateless pools which can spin up to run any job type on demand
* Memory becomes zonal caches rather than idle servers holding hot copies

We're not quite at the level of competing with Pinot serving straight from hot SSDs, but it will still be very competitive.
