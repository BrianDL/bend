# a fractional exponent and 0^0: 4^0.5 = 2, 0^0 = 1 (IEEE), 2^0.5 is
# irrational (1.4142135 in f32) and 2^10 = 1024. A lane that only handles
# integer exponents, or that follows a different 0^0 convention, shows.
import Base

law main.out:
  String

def main.out():
  F32.show(F32.pow(4.0, 0.5)) ++ " " ++ F32.show(F32.pow(0.0, 0.0)) ++ " "
    ++ F32.show(F32.pow(2.0, 0.5)) ++ " " ++ F32.show(F32.pow(2.0, 10.0))

law main:
  IO(Unit)

def main():
  IO.print(main.out())

#|2 1 1.4142135 1024
