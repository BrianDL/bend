# all three outcomes, including the top bit: 7 < 9, 9 = 9, 4294967295 > 0.
# A signed comparison puts the last one the other way. LT 0, EQ 1, GT 2 are
# packed as 0*100 + 1*10 + 2.
import Base

law cs:
  for c: Cmp
  U32

def cs(c):
  match c:
    case LT{}:
      0
    case EQ{}:
      1
    case GT{}:
      2

law main.out:
  U32

def main.out():
  U32.add(U32.mul(cs(U32.cmp(7, 9)), 100),
    U32.add(U32.mul(cs(U32.cmp(9, 9)), 10), cs(U32.cmp(4294967295, 0))))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))

#|12
