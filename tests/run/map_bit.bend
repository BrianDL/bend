# a set bit, a cleared bit, and the empty key: each probe answers 1 for the
# bit and 2 for the key coming back unchanged, so bit 0 of "a" = 3, bit 1 of
# "a" = 2, bit 0 of "" = 2, packed as 3*100 + 2*10 + 2. A lost key or an
# inverted bit changes a digit.
import Base

law probe:
  for want: String
  for r: String & Bool
  U32

def probe(want, r):
  (k, b) = r
  U32.add(Bool.to_u32(b), U32.mul(Bool.to_u32(String.eq(k, want)), 2))

law main.out:
  U32

def main.out():
  U32.add(U32.mul(probe("a", Map.bit("a", 0n)), 100),
    U32.add(U32.mul(probe("a", Map.bit("a", 1n)), 10),
      probe("", Map.bit("", 0n))))

law main:
  IO(Unit)

def main():
  IO.print(U32.show(main.out()))

#|322
