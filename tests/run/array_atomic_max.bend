# max in both orderings: cells 5 and 9, both against 7. max(5,7) stores 7
# and answers the old 5; max(9,7) keeps 9 and answers the old 9. A swapped
# comparison (min) gives 5 5 9 7 instead of 5 7 9 9.
import Base

law snd:
  for r: Array<U32> & U32
  U32

def snd(r):
  (a, v) = r
  v

law s4:
  for o0: U32
  for o1: U32
  for c0: U32
  for r: Array<U32> & U32
  String

def s4(o0, o1, c0, r):
  (a, c1) = r
  U32.show(o0) ++ " " ++ U32.show(c0) ++ " " ++ U32.show(o1) ++ " "
    ++ U32.show(c1)

law s3:
  for o0: U32
  for o1: U32
  for r: Array<U32> & U32
  String

def s3(o0, o1, r):
  (a, c0) = r
  s4(o0, o1, c0, Array.get(U32, a, 1))

law s2:
  for o0: U32
  for r: Array<U32> & U32
  String

def s2(o0, r):
  (a, o1) = r
  s3(o0, o1, Array.get(U32, a, 0))

law start:
  for r: Array<U32> & U32
  String

def start(r):
  (a, o0) = r
  s2(o0, Array.atomic.max(a, 1, 7))

law main.out:
  String

def main.out():
  start(Array.atomic.max(Array.set(U32, Array.set(U32,
    [0 : U32*4n], 0, 5), 1, 9), 0, 7))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|5 7 9 9
