// SQLite's amalgamation, compiled as it comes. Its code is SQLite's own, tested where it's made, so what this
// compiler would say about it (64-bit lengths kept in ints, MIN and MAX defined again beside Darwin's) is kept quiet
// here, the same in every build.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Weverything"
#include "sqlite3.c"
#pragma clang diagnostic pop
