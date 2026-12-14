# or at the boundary: the cell holds only the top bit, oring in the low 31
# bits returns the old 2147483648 and leaves every bit set (4294967295). A
# lane that loses the high bit shows a different old value.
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
  start(Array.atomic.or([2147483648 : U32*4n], 0, 2147483647))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|2147483648 4294967295
