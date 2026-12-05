# exch returns the OLD value and leaves the NEW one in the cell: 11 in,
# exchange for 22, so the call answers 11 and the cell then reads 22. An
# implementation that returns the new value, or that does not store it,
# changes one of the two numbers.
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
  start(Array.atomic.exch([11 : U32*4n], 0, 22))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|11 22
