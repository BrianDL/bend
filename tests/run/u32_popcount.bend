# zero, all bits set, one bit set, and the alternating mask: 0, 32, 1, 16,
# packed as 0*10^6 + 32*10^4 + 1*10^2 + 16 = 320116. A lane that counts with
# the wrong width, or that forgets the zero case, changes a digit.
import Base

law main.out:
  U32

def main.out():
  a = U32.from_nat(U32.popcount(0))
  b = U32.from_nat(U32.popcount(4294967295))
  c = U32.from_nat(U32.popcount(2147483648))
  d = U32.from_nat(U32.popcount(2863311530))
  U32.add(U32.mul(a, 1000000), U32.add(U32.mul(b, 10000),
    U32.add(U32.mul(c, 100), d)))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))

#|320116
