# the sign of a negative operand: fmod and JS % keep the dividend's sign,
# so -7.5 mod 2 = -1.5, 7.5 mod -2 = 1.5, -7.5 mod -2 = -1.5. A floor-mod
# lane (the sign of the divisor) answers 0.5 -0.5 0.5 instead.
import Base

law main.out:
  String

def main.out():
  F32.show(F32.mod(F32.neg(7.5), 2.0)) ++ " "
    ++ F32.show(F32.mod(7.5, F32.neg(2.0))) ++ " "
    ++ F32.show(F32.mod(F32.neg(7.5), F32.neg(2.0)))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|-1.5 1.5 -1.5
