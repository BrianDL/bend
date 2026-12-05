# add wraps at the U32 boundary: the cell holds 4294967295, the maximum,
# adding 1 returns that maximum and leaves the cell at 0. A 64-bit or
# saturating implementation returns a different pair.
import Base

law snd:
  for r: Array<U32> & U32
  U32

def snd(r):
  (a, v) = r
  v

law fin:
  for o: U32
  for a: Array<U32>
  String

def fin(o, a):
  +c = snd(Array.get(U32, a, 0))
  U32.show(o) ++ " " ++ U32.show(c)

law start:
  for r: Array<U32> & U32
  String

def start(r):
  (a, o) = r
  fin(o, a)

law main.out:
  String

def main.out():
  start(Array.atomic.add([4294967295 : U32*4n], 0, 1))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|4294967295 0
