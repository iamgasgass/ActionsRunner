// Una copia già compilata, e quindi firmata con l'app, di ogni istruzione di calcolo su vettori e numeri con la virgola.
// I registri sono fissi (risultato 0, operandi 1, 2 e 3): chi le usa ci mette prima i valori giusti. Così il risultato lo calcola
// il processore, bit per bit. Una combinazione che non esiste non dà fastidio: la esegue solo un programma che la contiene.
// Ogni voce sono due istruzioni: quella vera e `ret`.
#ifdef __APPLE__
#define SYMBOL(name) "_" #name
#else
#define SYMBOL(name) #name
#endif
#define TABLE(name, body) ".p2align 3\n.globl " SYMBOL(name) "\n" SYMBOL(name) ":\n" body

__asm__(
".text\n"
".macro odrun_op word\n .inst \\word\n ret\n.endm\n"
// Da `count` valori di un campo che comincia al bit `shift`, più `base`.
".macro odrun_1 base, count, shift\n .set odrun_i, 0\n .rept \\count\n odrun_op ((\\base) | (odrun_i << \\shift))\n .set odrun_i, odrun_i + 1\n .endr\n.endm\n"
".macro odrun_2 base, count, shift, count2, shift2\n .set odrun_j, 0\n .rept \\count2\n odrun_1 ((\\base) | (odrun_j << \\shift2)), \\count, \\shift\n .set odrun_j, odrun_j + 1\n .endr\n.endm\n"
".macro odrun_3 base, count, shift, count2, shift2, count3, shift3\n .set odrun_k, 0\n .rept \\count3\n odrun_2 ((\\base) | (odrun_k << \\shift3)), \\count, \\shift, \\count2, \\shift2\n .set odrun_k, odrun_k + 1\n .endr\n.endm\n"
// Tutto ciò che ha tre registri vettoriali: 0 Q U 01110 size x Rm(2) opcode(6) Rn(1) Rd(0), con i sei bit da 10 a 15.
TABLE(odrun_t_three, "odrun_3 0x0E020020, 64, 10, 8, 21, 4, 29\n")
// Gli stessi per un valore solo: 01 U 11110 …
TABLE(odrun_t_three_scalar, "odrun_3 0x5E020020, 64, 10, 8, 21, 2, 29\n")
// Con un registro solo, dove Rm fa parte dell'operazione (anche AES e SHA): 0 Q U 01110 size 1 opcode(12-20) 10.
TABLE(odrun_t_two, "odrun_3 0x0E200820, 512, 12, 4, 22, 4, 29\n")
TABLE(odrun_t_two_scalar, "odrun_3 0x5E200820, 512, 12, 4, 22, 2, 29\n")
// Copie tra elementi: 0 Q op 01110000 imm5 0 imm4 1.
TABLE(odrun_t_copy, "odrun_3 0x0E000420, 16, 11, 32, 16, 4, 29\n")
TABLE(odrun_t_copy_scalar, "odrun_1 0x5E000420, 32, 16\n")
// Estrazione (0 Q 101110 000 Rm 0 imm4 0), tabelle (0 Q 001110 000 Rm 0 len op 00, con i registri da 16).
TABLE(odrun_t_ext, "odrun_2 0x2E020020, 16, 11, 2, 30\n")
TABLE(odrun_t_tbl, "odrun_2 0x0E020200, 8, 12, 2, 30\n")
// Scorrimenti di una quantità fissa: 0 Q U 011110 immh immb opcode 1.
TABLE(odrun_t_shift, "odrun_3 0x0F000420, 32, 11, 128, 16, 4, 29\n")
TABLE(odrun_t_shift_scalar, "odrun_3 0x5F000420, 32, 11, 128, 16, 2, 29\n")
// Con un elemento: 0 Q U 01111 size L M Rm opcode H 0.
TABLE(odrun_t_element, "odrun_3 0x0F020020, 32, 11, 16, 20, 4, 29\n")
TABLE(odrun_t_element_scalar, "odrun_3 0x5F020020, 32, 11, 16, 20, 2, 29\n")
// Numeri con la virgola: 00011110 type 1 …
TABLE(odrun_t_fp1, "odrun_2 0x1E204020, 64, 15, 4, 22\n")
TABLE(odrun_t_fp2, "odrun_2 0x1E220820, 16, 12, 4, 22\n")
TABLE(odrun_t_fp3, "odrun_3 0x1F020C20, 2, 15, 2, 21, 4, 22\n")
TABLE(odrun_t_fcmp, "odrun_2 0x1E222020, 4, 3, 4, 22\n")
// Verso e da numeri interi: sf 0011110 type 1 rmode opcode 000000; con la virgola fissa: sf 0011110 type 0 rmode opcode scale.
TABLE(odrun_t_int, "odrun_3 0x1E200020, 32, 16, 4, 22, 2, 31\n")
TABLE(odrun_t_fix, "odrun_3 0x1E000020, 64, 10, 32, 16, 4, 22\n")
TABLE(odrun_t_fix64, "odrun_3 0x9E000020, 64, 10, 32, 16, 4, 22\n")
// Interi: 1 sf S 11010110 …
TABLE(odrun_t_crc, "odrun_2 0x1AC24020, 8, 10, 2, 31\n")
".purgem odrun_op\n.purgem odrun_1\n.purgem odrun_2\n.purgem odrun_3\n");

typedef const uint32_t Template[2];
extern Template odrun_t_three[], odrun_t_three_scalar[], odrun_t_two[], odrun_t_two_scalar[], odrun_t_copy[], odrun_t_copy_scalar[], odrun_t_ext[], odrun_t_tbl[], odrun_t_shift[], odrun_t_shift_scalar[], odrun_t_element[],
    odrun_t_element_scalar[], odrun_t_fp1[], odrun_t_fp2[], odrun_t_fp3[], odrun_t_fcmp[], odrun_t_int[], odrun_t_fix[], odrun_t_fix64[], odrun_t_crc[];
