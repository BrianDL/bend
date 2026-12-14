# xor at the boundary: the cell holds all 32 bits set, xoring the maximum
# returns the old maximum and leaves the cell at 0. A lane that keeps a sign
# or a 64th bit shows a different pair.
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
  start(Array.atomic.xor([4294967295 : U32*4n], 0, 4294967295))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|4294967295 0
