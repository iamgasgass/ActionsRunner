#include <cstdio>
#include <cstdlib>
#include <stdexcept>
#include <string>
struct Segno { int &volte; ~Segno() { volte++; } };
int main(int n, char **) {
    int chiusi = 0, presi = 0;
    puts("a"); try { throw 5; } catch (int x) { presi += x; } printf("%d\n", presi);
    puts("b"); try { Segno s{chiusi}; throw std::string("x"); } catch (const std::string &x) { presi++; } printf("%d %d\n", presi, chiusi);
    puts("c"); try { Segno s{chiusi}; std::stoi("no"); } catch (const std::invalid_argument &x) { presi++; } printf("%d %d\n", presi, chiusi);
    int numeri[] = {3, 1, 2};
    puts("d"); try { Segno s{chiusi}; qsort(numeri, 3, 4, [](const void *, const void *) -> int { throw 5; }); } catch (int x) { presi++; } printf("%d %d\n", presi, chiusi);
    puts("e"); if (n > 1) throw 7;
    return 9;
}
