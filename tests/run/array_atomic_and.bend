# and at the boundary: the cell holds all 32 bits set, anding with only the
# top bit set returns the old maximum and leaves exactly 2147483648. A lane
# that drops the high bit, or that uses a narrower word, shows here.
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
  start(Array.atomic.and([4294967295 : U32*4n], 0, 2147483648))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|4294967295 2147483648
