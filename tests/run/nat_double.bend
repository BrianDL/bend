# double at the top of the Nat range: the largest Nat is 2^48 - 1, so the
# largest safe double is 2^47 - 1, which must answer 2^48 - 2. A lane that
# doubles through a 32-bit word, or that overflows, shows a 0 here.
# (The issue asked for a value past 2^53; Nat's cap is 2^48 - 1, see the
# handoff, so no such value exists on any lane.) The three checks pack as
# 1*4 + 1*2 + 1 = 7.
import Base

def hi() -> Nat:
  Nat.mul(16777215n, 16777217n)

def top() -> Nat:
  Nat.sub(Nat.mul(16777216n, 8388608n), 1n)

def want() -> Nat:
  Nat.sub(hi(), 1n)

law main.out:
  U32

def main.out():
  b0 = Bool.to_u32(Nat.is_eq(Nat.double(top()), want()))
  b1 = Bool.to_u32(Nat.is_eq(Nat.double(3n), 6n))
  b2 = Bool.to_u32(Nat.is_eq(Nat.double(0n), 0n))
  U32.add(U32.mul(b0, 4), U32.add(U32.mul(b1, 2), b2))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))

#|7
