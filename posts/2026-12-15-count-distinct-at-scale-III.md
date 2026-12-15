---
title: Count Distinct at Scale III
og-description: Continued exploration of Probabilistic Data Structures, introducing the CPC sketch.
tags: scala, probabilistic data structures, big data
---

([previous article on Theta sketches](2023-03-30-count-distinct-at-scale-II.html))

In part 3 of this series I'll be going into the `Compressed Probabilistic Counting` sketch which allows us to store cardinality estimates in a way that's much smaller than HyperLogLog.

## Base Components

To start off with, just like HyperLogLog we need a set of buckets.

CPC hashes items to a `(row, column)` coordinate:

- the bottom `LgK` bits of the hash choose the **row** (the bucket), giving us `2 ^ LgK` rows
- the number of trailing zeroes in the remaining bits chooses the **column**

```scala
import scodec.bits._
import scala.util.hashing.MurmurHash3

type CouponGrid = Vector[Vector[Boolean]]

val LgK       = 10         // 1024 rows, small enough to run live in this post
// LgK: Int = 10
val K         = Math.pow(2, LgK).toInt
// K: Int = 1024
val Columns   = 65         // columns 0 to 64, col 64 needs 64 trailing zeroes in a 64 bit hash
// Columns: Int = 65

def emptyGrid: CouponGrid = Vector.fill(K)(Vector.fill(Columns)(false))

// use two 32-bit hashes to make a 64-bit hash
def hashItem(input: String): BitVector =
  BitVector.fromInt(MurmurHash3.stringHash(input, 0)) ++
    BitVector.fromInt(MurmurHash3.stringHash(input, 1))

def rowOf(hash: BitVector): Int =
  hash.take(LgK).toInt(signed = false)

def colOf(hash: BitVector): Int =
  Math.min(Columns - 1, java.lang.Long.numberOfTrailingZeros(hash.drop(LgK).toLong(signed = false)))
```

## Adding items and the HIP estimator

Adding an item is easy, we hash it, get the row and column, and mark that cell. If the cell's already marked we don't do anything.

The clever part is how we estimate cardinality. Instead of counting items, we keep two extra numbers:

- `remaining` (`R`): the total probability mass of cells we *haven't* marked yet, starting at `1.0`
- `hip` (`A`): an accumulator, starting at `0.0`

When we mark a new cell of probability `p`, we do:

```
A = A + 1 / R
R = R - p
```

This gives us A as an unbiased estimate of how many unique items we've seen.

It also gives us a better error constant than HyperLogLog, roughly `0.589 / sqrt(k)` against HyperLogLog's `0.693 / sqrt(k)`.

```scala
case class SimpleCpc(grid: CouponGrid, hip: Double, remaining: Double) {
  def add(hash: BitVector): SimpleCpc = {
    val row = rowOf(hash)
    val col = colOf(hash)
    if (grid(row)(col)) this
    else {
      val p = 1.0 / (K * Math.pow(2.0, col + 1))
      copy(
        grid      = grid.updated(row, grid(row).updated(col, true)),
        hip       = hip + 1.0 / remaining,
        remaining = remaining - p
      )
    }
  }

  def estimate: Double = hip
}

object SimpleCpc {
  val empty: SimpleCpc = SimpleCpc(emptyGrid, 0.0, 1.0)

  def fromItems(items: Seq[String]): SimpleCpc =
    items.foldLeft(empty)((sketch, item) => sketch.add(hashItem(item)))
}
```

We can see it in action, close to exact for small streams:

```scala
val small = SimpleCpc.fromItems((0 until 100).map(_.toString))
```

```scala
small.estimate
// res0: Double = 98.55089993132889
```

## Compressing the grid

Keeping the full grid would be pointless, we've actually set up the probabilities so that our columns fill in pretty predictably, so lets compress our grid.

The grid actually has 3 different zones:

1. **fully collected columns on the left**: once a column is all 1, it can never change, so we just keep track of how many full columns we've had and skip them
2. **the active window**: 8 columns where things are still filling in, stored raw as one byte per row (each bit is a column)
3. **unexpected 1s on the right**: columns past the window are so unlikely to be hit that any marked cell there is stored explicitly, as a `(row, column)` pair

```scala
case class CompressedCpc(
    windowStart: Int,
    window: Vector[BitVector],
    surprising: Set[(Int, Int)],
    merged: Boolean,
    hip: Double,
    remaining: Double
)

val WindowWidth = 8
// WindowWidth: Int = 8

def compress(sketch: SimpleCpc, merged: Boolean = false): CompressedCpc = {
  val columnCounts = (0 until Columns).map(col => sketch.grid.count(_(col)))
  val windowStart  = columnCounts.indexWhere(_ < K) match {
    case -1 => Columns
    case w  => w
  }
  val window = Vector.tabulate(K) { row =>
    BitVector.bits((0 until WindowWidth).map { d =>
      val col = windowStart + d
      col < Columns && sketch.grid(row)(col)
    })
  }
  val surprising = (for {
    row <- 0 until K
    col <- (windowStart + WindowWidth) until Columns
    if sketch.grid(row)(col)
  } yield (row, col)).toSet

  CompressedCpc(windowStart, window, surprising, merged, sketch.hip, sketch.remaining)
}

def decompress(c: CompressedCpc): CouponGrid =
  Vector.tabulate(K) { row =>
    Vector.tabulate(Columns) { col =>
      if (col < c.windowStart) true
      else if (col < c.windowStart + WindowWidth) c.window(row)(col - c.windowStart)
      else c.surprising.contains((row, col))
    }
  }
```

We can check it round-trips losslessly:

```scala
val big        = SimpleCpc.fromItems((0 until 10000).map(_.toString))
val compressed = compress(big)
```

```scala
decompress(compressed) == big.grid
// res1: Boolean = true
compressed.windowStart
// res2: Int = 0
```

And the payoff, `(items, collected cells, window start, surprises, compressed bytes)` — the collected cells grow with `log(n)` while the compressed size stays roughly flat:

```scala
import squants.information._

// Turn a data size into something friendly for a human
def humanize(input: Information): Information =
  input.in(List(Bytes, Kilobytes, Megabytes, Gigabytes)
    .findLast(unit => unit(1) < input).getOrElse(Bits)).rounded(2)

def compressedBytes(c: CompressedCpc): Information =
  Bytes(1 + c.window.size + c.surprising.size * 4) // windowStart + one byte per row + 4 bytes per surprise

(4 to 6).map { power =>
  val n      = Math.pow(10, power).toInt
  val sketch = SimpleCpc.fromItems((0 until n).map(_.toString))
  val packed = compress(sketch)
  val cells  = sketch.grid.map(_.count(identity)).sum
  (n, cells, packed.windowStart, packed.surprising.size, humanize(compressedBytes(packed)))
}
// res3: IndexedSeq[(Int, Int, Int, Int, Information)] = Vector(
//   (10000, 3749, 0, 42, 1.19 KB),
//   (100000, 7116, 3, 43, 1.2 KB),
//   (1000000, 10530, 7, 24, 1.12 KB)
// )
```

Real implementations will apply an extra compression algorithm here, going even smaller.

## Merging sketches

To merge the grids we just union them cell by cell.

`R` can be rebuilt from `1` minus the total probability mass of the collected cells.

The problem is that `A` is part of our history, so that can't really be merged or rebuilt nicely, so we need a new estimator.

```scala
def merge(a: SimpleCpc, b: SimpleCpc): SimpleCpc = {
  val grid = Vector.tabulate(K, Columns) { (row, col) =>
    a.grid(row)(col) || b.grid(row)(col)
  }
  val mass = (for {
    row <- 0 until K
    col <- 0 until Columns
    if grid(row)(col)
  } yield 1.0 / (K * Math.pow(2.0, col + 1))).sum
  SimpleCpc(grid, hip = 0.0, remaining = 1.0 - mass) // hip is meaningless after a merge
}
```

## The ICON estimator

ICON only looks at the collected cells, which makes it merge-safe. It asks: for what `n` would we *expect* to have collected this many cells? The expected number of collected cells after `n` distinct items is:

`E[C | n] = k * sum over columns j of (1 - (1 - p_j) ^ n)`

There's no neat closed form to invert, so we just binary search for the `n` whose expected coupons matches the number we actually collected.

```scala
def expectedCoupons(n: Double): Double = {
  var sum = 0.0
  var col = 0
  while (col < Columns) {
    val p = 1.0 / (K * Math.pow(2.0, col + 1))
    sum += 1 - Math.pow(1 - p, n)
    col += 1
  }
  sum * K
}

def iconEstimate(grid: CouponGrid): Double = {
  val collected = grid.map(_.count(identity)).sum.toDouble
  if (collected == 0) 0.0
  else {
    var lo   = 0.0
    var hi   = 1e15
    var step = 0
    while (step < 100) {
      val mid = (lo + hi) / 2
      if (expectedCoupons(mid) < collected) lo = mid else hi = mid
      step += 1
    }
    (lo + hi) / 2
  }
}
```

Both estimators agree to within their error constants, ICON is just the one that survives a merge:

```scala
val allItems = (0 until 1000).map(_.toString)
val left     = SimpleCpc.fromItems(allItems.zipWithIndex.collect { case (s, i) if i % 2 == 0 => s })
val right    = SimpleCpc.fromItems(allItems.zipWithIndex.collect { case (s, i) if i % 2 == 1 => s })
val merged   = merge(left, right)
```

```scala
left.estimate
// res4: Double = 491.0427559925227
right.estimate
// res5: Double = 508.65905432235513
left.estimate + right.estimate
// res6: Double = 999.7018103148778
iconEstimate(merged.grid)
// res7: Double = 1019.5628023317579
iconEstimate(left.grid)
// res8: Double = 492.90472425528014
```
