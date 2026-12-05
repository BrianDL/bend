# all three outcomes at high magnitude, the two largest Nats: 2^48 - 2 and
# 2^48 - 1 differ by one, so a lane that compares through a narrower word
# loses the distinction. LT 0, EQ 1, GT 2 are packed as 0*100 + 1*10 + 2.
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

def hi() -> Nat:
  Nat.mul(16777215n, 16777217n)

def lo() -> Nat:
  Nat.sub(hi(), 1n)

law main.out:
  U32

def main.out():
  U32.add(U32.mul(cs(Nat.cmp(lo(), hi())), 100),
    U32.add(U32.mul(cs(Nat.cmp(hi(), hi())), 10), cs(Nat.cmp(hi(), lo()))))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))

#|12
