# fadd must round to binary32, not binary64: 2^24 + 1 is not representable
# in f32, so the correct cell stays at 16777216 and the call answers
# 16777216. An implementation that adds in f64 (or stores f64) answers
# 16777217, so the pair shows the rounding.
import Base

law snd:
  for r: Array<F32> & F32
  F32

def snd(r):
  (a, v) = r
  v

law fin:
  for o: F32
  for a: Array<F32>
  String

def fin(o, a):
  +c = snd(Array.get(F32, a, 0))
  F32.show(o) ++ " " ++ F32.show(c)

law start:
  for r: Array<F32> & F32
  String

def start(r):
  (a, o) = r
  fin(o, a)

law main.out:
  String

def main.out():
  start(Array.atomic.fadd([16777216.0 : F32*4n], 0, 1.0))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|16777216 16777216
