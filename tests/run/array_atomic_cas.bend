# cas must not write when the old value does not match: cell 0 starts at 7,
# a cas expecting 5 fails and leaves it 7, a cas expecting 7 succeeds and
# leaves it 9. The four numbers are packed so a write on the failure path,
# a returned new value, or a lost write each change the answer:
# old1 * 10^6 + cell1 * 10^4 + old2 * 10^2 + cell2 = 7070709
import Base

law snd:
  for r: Array<U32> & U32
  U32

def snd(r):
  (a, v) = r
  v

law fin:
  for o1: U32
  for c1: U32
  for r: Array<U32> & U32
  U32

def fin(o1, c1, r):
  (a, o2) = r
  +c2 = snd(Array.get(U32, a, 0))
  U32.add(U32.add(U32.add(U32.mul(o1, 1000000), U32.mul(c1, 10000)),
    U32.mul(o2, 100)), c2)

law after_fail:
  for o1: U32
  for r: Array<U32> & U32
  U32

def after_fail(o1, r):
  (a1, c1) = r
  fin(o1, c1, Array.atomic.cas(a1, 0, 7, 9))

law start:
  for r: Array<U32> & U32
  U32

def start(r):
  (a1, o1) = r
  after_fail(o1, Array.get(U32, a1, 0))

law main.out:
  U32

def main.out():
  start(Array.atomic.cas([7 : U32*4n], 0, 5, 9))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))

#|7070709
