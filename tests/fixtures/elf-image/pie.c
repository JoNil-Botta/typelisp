#include <stdio.h>
int counter = 3;
int main(int argc, char **argv) { counter += argc; printf("%s %d\n", argv[0], counter); return 0; }
