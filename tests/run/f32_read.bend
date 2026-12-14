# a decimal that needs full binary32 round-tripping: 1.23456789012345
# rounds once to 1.2345679, 16777217 rounds to the even 16777216, and 0.1
# is the shortest form of its binary32. Reading through f64 first, or
# truncating instead of rounding to nearest even, changes a digit.
import Base

law bits:
  for m: Maybe<&2, F32>
  F32

def bits(m):
  match m:
    case None{}:
      0.0
    case Some{F32{w}}:
      F32{w}

law main.out:
  String

def main.out():
  F32.show(bits(F32.read("1.23456789012345"))) ++ " "
    ++ F32.show(bits(F32.read("16777217"))) ++ " "
    ++ F32.show(bits(F32.read("0.1")))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|1.2345679 16777216 0.1
