---
title: Count Distinct at Scale III
og-description: Continued exploration of Probabilistic Data Structures, introducing the CPC sketch.
tags: scala, probabilistic data structures, big data
---

([previous article on Theta sketches](2023-03-30-count-distinct-at-scale-II.html))

In part 3 of this series I'll be going into the `Compressed Probability Sketch` which allows us to store cardinality estimates in a way that's much smaller than HyperLogLog.

## Base Components

To start off with we need a set of buckets
