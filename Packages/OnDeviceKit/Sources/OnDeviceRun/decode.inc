// Dall'istruzione a chi la esegue. La forma dei campi è quella del manuale di ARM (DDI 0487, capitolo C4).

#define BITS(high, low) ((word >> (low)) & ((1u << ((high) - (low) + 1)) - 1))
#define BIT(at) ((word >> (at)) & 1)
/// Il numero con segno in quei bit.
#define SIGNED(high, low) ((int32_t)(word << (31 - (high))) >> (31 - (high) + (low)))
#define PICK(name) (wide ? name##_x : name##_w)

/// La maschera scritta in un'istruzione logica; falso se non è valida. - key: N, immr e imms.
static bool mask(unsigned key, uint64_t *out) {
    unsigned n = key >> 12, r = key >> 6 & 63, s = key & 63, combined = n << 6 | (~s & 63);
    if (!combined) return false;
    unsigned length = 31 - (unsigned)__builtin_clz(combined);
    if (length < 1) return false;
    unsigned size = 1u << length, levels = size - 1;
    s &= levels; r &= levels;
    if (s == levels) return false;
    uint64_t value = ones(s + 1);
    if (r) value = (value >> r | value << (size - r)) & ones(size);
    for (; size < 64; size *= 2) value |= value << size;
    *out = value;
    return true;
}

static Handler integer_immediate(Op *op, uint32_t word, uint64_t *problem) {
    bool wide = BIT(31);
    unsigned rd = BITS(4, 0), rn = BITS(9, 5);
    switch (BITS(25, 23)) {
    case 0: case 1:
        op->d = rd == 31 ? TRASH : rd;
        if (wide) { op->i = SIGNED(23, 5) * 4 + (int)BITS(30, 29); return adrp; }
        op->i = SIGNED(23, 5) * 4 + (int)BITS(30, 29);
        return adr;
    case 2: {
        op->i = (int32_t)(BITS(21, 10) << (BIT(22) ? 12 : 0));
        op->n = rn == 31 ? SP : rn;
        op->d = rd == 31 ? (BIT(29) ? TRASH : SP) : rd;
        switch (BITS(30, 29)) { case 0: return PICK(add_i); case 1: return PICK(adds_i); case 2: return PICK(sub_i); default: return PICK(subs_i); }
    }
    case 4: {
        if (!wide && BIT(22)) break;
        op->i = (int32_t)BITS(22, 10);
        uint64_t value;
        if (!mask((unsigned)op->i, &value)) break;
        masks[1][op->i] = value; masks[0][op->i] = (uint32_t)value;
        op->n = rn;
        op->d = rd == 31 ? (BITS(30, 29) == 3 ? TRASH : SP) : rd;
        switch (BITS(30, 29)) { case 0: return PICK(and_i); case 1: return PICK(orr_i); case 2: return PICK(eor_i); default: return PICK(ands_i); }
    }
    case 5:
        op->d = rd == 31 ? TRASH : rd; op->i = (int32_t)BITS(20, 5); op->a = BITS(22, 21) * 16;
        if (!wide && BIT(22)) break;
        switch (BITS(30, 29)) { case 0: return PICK(movn); case 2: return PICK(movz); case 3: return PICK(movk); default: break; }
        break;
    case 6:
        op->n = rn; op->d = rd == 31 ? TRASH : rd; op->m = BITS(21, 16); op->a = BITS(15, 10);
        if (BIT(22) != wide || (!wide && (op->m > 31 || op->a > 31))) break;
        switch (BITS(30, 29)) { case 0: return PICK(sbfm); case 1: return PICK(bfm); case 2: return op->a == (wide ? 63 : 31) ? PICK(lsr_i) : PICK(ubfm); default: break; }
        break;
    case 7:
        op->n = rn; op->d = rd == 31 ? TRASH : rd; op->m = BITS(20, 16); op->a = BITS(15, 10);
        if (BITS(30, 29) || BIT(21) || BIT(22) != wide || (!wide && op->a > 31)) break;
        return PICK(extr);
    }
    *problem = 1;
    return NULL;
}

static Handler integer_register(Op *op, uint32_t word, uint64_t *problem) {
    bool wide = BIT(31);
    unsigned rd = BITS(4, 0), rn = BITS(9, 5), rm = BITS(20, 16);
    op->d = rd == 31 ? TRASH : rd; op->n = rn; op->m = rm;
    if (BITS(28, 24) == 0x0A) {
        op->a = BITS(23, 22); op->i = (int32_t)BITS(15, 10);
        if (!wide && op->i > 31) goto bad;
        switch (BITS(30, 29) << 1 | BIT(21)) {
        case 0: return PICK(and_s); case 1: return PICK(bic_s); case 2: return rn == 31 && !op->i ? PICK(mov_r) : PICK(orr_s); case 3: return PICK(orn_s);
        case 4: return PICK(eor_s); case 5: return PICK(eon_s); case 6: return PICK(ands_s); default: return PICK(bics_s);
        }
    }
    if (BITS(28, 24) == 0x0B) {
        if (BIT(21)) {
            op->n = rn == 31 ? SP : rn; if (rd == 31 && !BIT(29)) op->d = SP;
            op->a = BITS(15, 13); op->i = (int32_t)BITS(12, 10);
            if (BITS(23, 22) || op->i > 4) goto bad;
            switch (BITS(30, 29)) { case 0: return PICK(add_e); case 1: return PICK(adds_e); case 2: return PICK(sub_e); default: return PICK(subs_e); }
        }
        op->a = BITS(23, 22); op->i = (int32_t)BITS(15, 10);
        if (op->a == 3 || (!wide && op->i > 31)) goto bad;
        bool plain = !op->i;
        switch (BITS(30, 29)) { case 0: return plain ? PICK(add_r) : PICK(add_s); case 1: return PICK(adds_s); case 2: return plain ? PICK(sub_r) : PICK(sub_s); default: return PICK(subs_s); }
    }
    if (BITS(28, 24) == 0x1B) {
        op->a = BITS(14, 10);
        switch (BITS(23, 21) << 1 | BIT(15)) {
        case 0: return PICK(madd); case 1: return PICK(msub);
        case 2: if (wide) return smaddl; break; case 3: if (wide) return smsubl; break; case 4: if (wide) return smulh; break;
        case 10: if (wide) return umaddl; break; case 11: if (wide) return umsubl; break; case 12: if (wide) return umulh; break;
        default: break;
        }
        goto bad;
    }
    if (BITS(28, 24) == 0x1A) switch (BITS(23, 21)) {
    case 0:
        if (BITS(15, 10)) goto bad;
        switch (BITS(30, 29)) { case 0: return PICK(adc); case 1: return PICK(adcs); case 2: return PICK(sbc); default: return PICK(sbcs); }
    case 2:
        if (!BIT(29) || BIT(10) || BIT(4)) goto bad;
        op->i = (int32_t)BITS(15, 12); op->a = BITS(3, 0); op->d = BIT(11);
        return BIT(30) ? PICK(ccmp) : PICK(ccmn);
    case 4:
        if (BIT(29) || BIT(11)) goto bad;
        op->i = (int32_t)BITS(15, 12);
        switch (BIT(30) << 1 | BIT(10)) { case 0: return PICK(csel); case 1: return PICK(csinc); case 2: return PICK(csinv); default: return PICK(csneg); }
    case 6:
        if (BIT(29)) goto bad;
        if (BIT(30)) {
            if (rm == 1) return nop; // Firme dei puntatori: in un'app arm64 non fanno nulla.
            switch (BITS(15, 10)) {
            case 0: return PICK(rbit); case 1: return PICK(rev16); case 2: return wide ? rev32_x : rev_w; case 3: if (wide) return rev_x; goto bad; case 4: return PICK(clz); case 5: return PICK(cls); default: goto bad;
            }
        }
        switch (BITS(15, 10)) {
        case 2: return PICK(udiv); case 3: return PICK(sdiv); case 8: return PICK(lslv); case 9: return PICK(lsrv); case 10: return PICK(asrv); case 11: return PICK(rorv);
        case 12: if (wide) { op->m = 31; op->a = 0; op->i = 0; return orr_s_x; } goto bad; // pacga: nessuna firma
        case 16: case 17: case 18: case 19: case 20: case 21: case 22: case 23: op->i = (int32_t)(wide << 3 | BITS(12, 10)); return crc;
        default: goto bad;
        }
    default: break;
    }
bad:
    *problem = 1;
    return NULL;
}

static Handler branch(Op *op, uint32_t word, uint64_t *problem) {
    unsigned rt = BITS(4, 0);
    if (BITS(30, 26) == 5) { op->i = SIGNED(25, 0); return BIT(31) ? bl : b; }
    if (BITS(30, 25) == 0x1A) { op->d = rt; op->i = SIGNED(23, 5); return BIT(31) ? (BIT(24) ? cbnz_x : cbz_x) : (BIT(24) ? cbnz_w : cbz_w); }
    if (BITS(30, 25) == 0x1B) { op->d = rt; op->a = BIT(31) << 5 | BITS(23, 19); op->i = SIGNED(18, 5); return BIT(24) ? tbnz : tbz; }
    if (BITS(31, 24) == 0x54) { op->i = SIGNED(23, 5); return conditions[BITS(3, 0)]; }
    if (BITS(31, 25) == 0x6B) {
        op->n = BITS(9, 5);
        switch (BITS(23, 21)) { // Il bit 24 distingue solo le forme con la firma.
        case 0: return br; case 1: return blr;
        case 2: if (op->n == 31 && BIT(11)) op->n = 30; return br;
        default: break;
        }
    }
    if (BITS(31, 21) == 0x6A1) { op->i = (int32_t)BITS(20, 5); return breakpoint; }
    if (BITS(31, 22) == 0x354) {
        unsigned key = BITS(20, 5);
        op->d = rt == 31 ? TRASH : rt;
        if (BIT(21)) switch (key) { case 0xDA10: return get_nzcv; case 0xDA20: return get_fpcr; case 0xDA21: return get_fpsr; case 0xDE82: return get_tpidr; case 0xDE83: return get_tpidrro; case 0xDF02: return get_cntvct; case 0xDF00: return get_cntfrq; case 0xD807: return get_dczid; case 0xD801: return get_ctr; default: goto bad; }
        op->d = rt;
        switch (key) { case 0xDA10: return put_nzcv; case 0xDA20: return put_fpcr; case 0xDA21: return put_fpsr; default: break; }
        if (BITS(20, 12) == 0x32 && rt == 31) { // Suggerimenti; xpaclri toglie una firma che non c'è.
            return nop;
        }
        if (BITS(20, 12) == 0x33 && rt == 31) return BITS(7, 5) == 2 ? clrex : barrier;
        if (BITS(20, 12) == 0x40 && BITS(7, 5) == 0) return cfinv;
        if (BITS(20, 5) == 0x5BA1) return dc_zva;
        if (BITS(20, 16) == 0x0B && BITS(15, 12) == 7) return nop; // Pulizia delle cache.
    }
bad:
    *problem = 1;
    return NULL;
}

static Handler memory(Op *op, uint32_t word, uint64_t *problem) {
    unsigned rt = BITS(4, 0), rn = BITS(9, 5), size = BITS(31, 30);
    bool vector = BIT(26);
    op->n = rn == 31 ? SP : rn;
    if (BITS(29, 24) == 0x0C || BITS(29, 24) == 0x0D) { // Strutture intrecciate: 0 Q 001100 / 001101
        if (BIT(31)) goto bad;
        unsigned rm = BITS(20, 16);
        op->d = rt; op->i = (int32_t)word; op->m = !BIT(23) ? TRASH : rm == 31 ? ZERO : rm;
        if (BIT(24)) return lane;
        static const uint16_t valid = 1 << 0 | 1 << 2 | 1 << 4 | 1 << 6 | 1 << 7 | 1 << 8 | 1 << 10;
        if (BIT(21) || !(valid >> BITS(15, 12) & 1)) goto bad;
        return interleaved;
    }
    if (BITS(29, 24) == 0x08) { // Esclusivi e ordinati.
        static const Handler loads[] = SIZES(ldxr), stores[] = SIZES(stxr), acquire[] = SIZES(ldar), release[] = SIZES(stlr), swaps[] = SIZES(cas);
        unsigned rs = BITS(20, 16), rt2 = BITS(14, 10), kind = BIT(23) << 2 | BIT(22) << 1 | BIT(21);
        switch (kind) {
        case 0: op->d = rt; op->m = rs == 31 ? TRASH : rs; return stores[size];
        case 2: op->d = rt == 31 ? TRASH : rt; return loads[size];
        case 4: op->d = rt; return release[size];
        case 6: op->d = rt == 31 ? TRASH : rt; return acquire[size];
        case 5: case 7: op->d = rt; op->m = rs; if (rt2 != 31) goto bad; return swaps[size];
        case 1: case 3:
            if (size >= 2) {
                if (kind == 1) { op->d = rt; op->m = rt2; op->a = rs == 31 ? TRASH : rs; return size == 3 ? stxp_x : stxp_w; }
                op->d = rt == 31 ? TRASH : rt; op->m = rt2 == 31 ? TRASH : rt2;
                return size == 3 ? ldxp_x : ldxp_w;
            }
            op->d = rt; op->m = rs;
            if (rt2 != 31 || rt & 1 || rs & 1) goto bad;
            return size == 1 ? casp_x : casp_w;
        }
    }
    if (BITS(29, 27) == 3 && BITS(25, 24) == 0) { // Costanti accanto al codice.
        op->i = SIGNED(23, 5) * 4;
        if (vector) { op->d = rt; if (size == 3) goto bad; return size == 0 ? vldrs_l : size == 1 ? vldrd_l : vldrq_l; }
        op->d = rt == 31 ? TRASH : rt;
        return size == 0 ? ldrw_l : size == 1 ? ldrx_l : size == 2 ? ldrsw_l : nop;
    }
    if (BITS(29, 27) == 5) { // Coppie.
        static const Handler words[][3] = {ALL_PAIRS(stpw), ALL_PAIRS(ldpw), ALL_PAIRS(stpx), ALL_PAIRS(ldpx)}, signs[3] = ALL_PAIRS(ldpsw);
        static const Handler vectors[][3] = {ALL_PAIRS(vstps), ALL_PAIRS(vldps), ALL_PAIRS(vstpd), ALL_PAIRS(vldpd), ALL_PAIRS(vstpq), ALL_PAIRS(vldpq)};
        unsigned form = BITS(24, 23), rt2 = BITS(14, 10), load = BIT(22);
        form = form == 0 ? 2 : form == 1 ? 0 : form == 3 ? 1 : 2;
        op->d = rt; op->m = rt2;
        if (vector) { if (size == 3) goto bad; op->i = SIGNED(21, 15) * (4 << size); return vectors[size * 2 + load][form]; }
        if (load) { if (rt == 31) op->d = TRASH; if (rt2 == 31) op->m = TRASH; }
        if (size == 1) { if (!load) goto bad; op->i = SIGNED(21, 15) * 4; return signs[form]; }
        if (size == 3) goto bad;
        op->i = SIGNED(21, 15) * (size ? 8 : 4);
        return words[(size ? 2 : 0) + load][form];
    }
    if (BITS(29, 24) == 0x19 && !BIT(21) && !BITS(11, 10)) { // ldapur e stlur.
        static const Handler acquire[] = SIZES(ldar), release[] = SIZES(stlr);
        op->i = SIGNED(20, 12);
        if (BITS(23, 22) == 0) { op->d = rt; return release[size]; }
        if (BITS(23, 22) == 1) { op->d = rt == 31 ? TRASH : rt; return acquire[size]; }
        goto bad;
    }
    if (BITS(29, 27) == 7) {
        unsigned opc = BITS(23, 22), form;
        if (!BIT(24) && BIT(21) && BITS(11, 10) == 0) { // Operazioni in un colpo solo.
            static const Handler adds[] = SIZES(ldadd), clears[] = SIZES(ldclr), flips[] = SIZES(ldeor), sets[] = SIZES(ldset), swaps[] = SIZES(swp), limits[] = SIZES(ldlim), acquire[] = SIZES(ldar);
            if (vector) goto bad;
            op->d = rt == 31 ? TRASH : rt; op->m = BITS(20, 16);
            switch (BITS(15, 12)) {
            case 0: return adds[size]; case 1: return clears[size]; case 2: return flips[size]; case 3: return sets[size];
            case 4: case 5: case 6: case 7: op->a = BITS(13, 12); return limits[size];
            case 8: return swaps[size]; case 12: op->i = 0; return acquire[size];
            default: goto bad;
            }
        }
        unsigned scale = vector && opc >= 2 ? 4 : size;
        if (vector && opc >= 2 && size) goto bad;
        if (BIT(24)) { form = 0; op->i = (int32_t)(BITS(21, 10) << scale); }
        else if (BIT(21)) {
            if (BITS(11, 10) != 2 || !BIT(14)) goto bad;
            form = 3; op->m = BITS(20, 16); op->a = BITS(15, 13); op->i = BIT(12) ? (int32_t)scale : 0;
        } else {
            static const unsigned forms[] = {0, 2, 0, 1};
            form = forms[BITS(11, 10)]; op->i = SIGNED(20, 12);
        }
        if (vector) {
            static const Handler loads[5][4] = {ALL(vldrb), ALL(vldrh), ALL(vldrs), ALL(vldrd), ALL(vldrq)}, stores[5][4] = {ALL(vstrb), ALL(vstrh), ALL(vstrs), ALL(vstrd), ALL(vstrq)};
            op->d = rt;
            return opc & 1 ? loads[scale][form] : stores[scale][form];
        }
        static const Handler loads[4][4] = {ALL(ldrb), ALL(ldrh), ALL(ldrw), ALL(ldrx)}, stores[4][4] = {ALL(strb), ALL(strh), ALL(strw), ALL(strx)}, wide[3][4] = {ALL(ldrsbx), ALL(ldrshx), ALL(ldrswx)}, narrow[2][4] = {ALL(ldrsbw), ALL(ldrshw)};
        op->d = opc && rt == 31 ? TRASH : rt;
        if (opc == 0) return stores[size][form];
        if (opc == 1) return loads[size][form];
        if (opc == 2) return size == 3 ? nop : wide[size][form];
        if (size < 2) return narrow[size][form];
    }
bad:
    *problem = 1;
    return NULL;
}

static Handler vector(Op *op, uint32_t word, uint64_t *problem) {
    unsigned rd = BITS(4, 0), rn = BITS(9, 5), rm = BITS(20, 16);
    op->d = rd; op->n = rn; op->m = rm;
    if (BITS(30, 24) == 0x1E || BITS(30, 24) == 0x1F) { // Un numero con la virgola per volta.
        unsigned type = BITS(23, 22);
        if (BIT(24)) { if (BIT(31)) goto bad; op->a = BITS(14, 10); op->i = (int32_t)(type << 2 | BIT(21) << 1 | BIT(15)); return v_fp3; }
        bool wide = BIT(31);
        if (!BIT(21)) { // Con la virgola fissa.
            unsigned kind = BITS(20, 16);
            op->i = (int32_t)(type << 11 | kind << 6 | BITS(15, 10));
            if (kind == 2 || kind == 3) return wide ? v_fix64_from : v_fix_from;
            if (kind == 0x18 || kind == 0x19) { op->d = rd == 31 ? TRASH : rd; return wide ? v_fix64_to : v_fix_to; }
            goto bad;
        }
        if (BITS(15, 10) == 0) {
            unsigned kind = BITS(18, 16);
            op->i = (int32_t)(wide << 7 | type << 5 | BITS(20, 16));
            if (kind == 2 || kind == 3 || kind == 7) return v_int_from;
            op->d = rd == 31 ? TRASH : rd;
            return v_int_to;
        }
        if (wide) goto bad;
        switch (BITS(11, 10)) {
        case 1: op->d = BITS(15, 12); op->a = BITS(3, 0); op->i = (int32_t)(type << 2 | BIT(4) << 1); return v_fccmp;
        case 2: op->i = (int32_t)(type << 4 | BITS(15, 12)); return v_fp2;
        case 3: op->a = BITS(15, 12); op->i = (int32_t)type; return v_fcsel;
        default: break;
        }
        if (BIT(12)) { if (rn) goto bad; op->i = (int32_t)BITS(20, 13); op->a = type; return v_fmov_i; }
        if (BIT(13)) { op->i = (int32_t)(type << 2 | BITS(4, 3)); return v_fcmp; }
        if (BIT(14)) { op->i = (int32_t)(type << 6 | BITS(20, 15)); return v_fp1; }
        goto bad;
    }
    if (BITS(31, 24) == 0xCE && !BIT(15) && BITS(23, 22) == 0) { op->a = BITS(14, 10); return BIT(21) ? v_bcax : v_eor3; }
    if (BITS(31, 21) == 0x674) { op->a = BITS(15, 10); return v_xar; }
    if (BITS(31, 21) == 0x673 && BITS(15, 10) == 0x23) return v_rax1;
    if (BIT(31)) goto bad;
    unsigned q = BIT(30), u = BIT(29);
    bool scalar = BIT(28);
    // Nelle forme per un valore solo il bit Q è sempre 1.
    if (scalar && !q) goto bad;
    if (BITS(27, 25) != 7) goto bad;
    unsigned high = scalar ? u : q << 1 | u;
    if (BIT(24)) {
        if (!BIT(10)) { // Con un elemento.
            op->i = (int32_t)(high << 9 | BITS(23, 20) << 5 | BITS(15, 11));
            // Con elementi di 16 bit il registro ha solo quattro bit: il quinto fa parte della posizione.
            unsigned size = BITS(23, 22), kind = BITS(15, 12);
            bool isShort = size == 0 ? kind != 15 || u : size == 1 ? (kind != 15 || u) && !(u && (kind & 9) == 1) : size == 2 ? (kind & 11) == (u ? 8 : 0) : kind == 15 && !u;
            if (isShort) op->m = rm & 15; else op->i &= ~(1 << 5);
            return scalar ? v_element_scalar : v_element;
        }
        if (BIT(23)) goto bad;
        if (!BITS(22, 19)) {
            if (scalar || BIT(11)) goto bad;
            op->n = q; op->m = BITS(15, 12); op->a = u; op->i = (int32_t)(BITS(18, 16) << 5 | BITS(9, 5));
            return v_immediate;
        }
        op->i = (int32_t)(high << 12 | BITS(22, 16) << 5 | BITS(15, 11));
        return scalar ? v_shift_scalar : v_shift;
    }
    if (BIT(21) && BITS(11, 10) == 2) { op->m = rn; op->i = (int32_t)(high << 11 | BITS(23, 22) << 9 | BITS(20, 12)); return scalar ? v_two_scalar : v_two; }
    if (BITS(23, 21) == 0 && BIT(10) && !BIT(15)) {
        unsigned kind = BITS(14, 11);
        if (scalar) { if (u || kind) goto bad; op->i = (int32_t)rm; return v_copy_scalar; }
        op->i = (int32_t)(high << 9 | rm << 4 | kind);
        if (!u) {
            if (kind == 1 || kind == 3) return v_copy_from;
            if (kind == 5 || kind == 7) { op->d = rd == 31 ? TRASH : rd; return v_copy_to; }
            if (kind) goto bad;
        }
        return v_copy;
    }
    if (!scalar && BITS(23, 21) == 0 && !BIT(15) && BITS(11, 10) == 0) {
        if (!u) { op->i = (int32_t)(q << 3 | BITS(14, 12)); return v_tbl; }
    }
    if (!scalar && u && BITS(23, 21) == 0 && !BIT(15) && !BIT(10)) { op->i = (int32_t)(q << 4 | BITS(14, 11)); return v_ext; }
    op->i = (int32_t)(high << 9 | BITS(23, 21) << 6 | BITS(15, 10));
    return scalar ? v_three_scalar : v_three;
bad:
    *problem = 1;
    return NULL;
}

/// Legge l'istruzione di `op`, la prima volta che si esegue.
static Handler decode(CPU *c, const Op *slot) {
    Op *op = (Op *)slot;
    if (slot - c->ops >= (long)((c->end - c->start) / 4)) stop(ODRUN_TRAPPED, 0, "il programma è uscito dal suo codice");
    uint32_t word = *(const uint32_t *)(here(c, slot) + (uint64_t)c->shift);
    uint64_t problem = 0;
    Op made = {.d = 0};
    Handler run = NULL;
    switch (BITS(28, 25)) {
    case 8: case 9: run = integer_immediate(&made, word, &problem); break;
    case 10: case 11: run = branch(&made, word, &problem); break;
    case 4: case 6: case 12: case 14: run = memory(&made, word, &problem); break;
    case 5: case 13: run = integer_register(&made, word, &problem); break;
    case 7: case 15: run = vector(&made, word, &problem); break;
    default: break;
    }
    if (!run) { made.i = (int32_t)word; run = unknown; }
    if (c->starts) {
        static const Handler changed[][2] = {
            {strx_i, strx_out_i}, {strx_pre, strx_out_pre}, {strx_post, strx_out_post}, {strx_r, strx_out_r}, {ldrx_i, ldrx_in_i}, {ldrx_pre, ldrx_in_pre}, {ldrx_post, ldrx_in_post}, {ldrx_r, ldrx_in_r},
            {stpx_i, stpx_out_i}, {stpx_pre, stpx_out_pre}, {stpx_post, stpx_out_post}, {ldpx_i, ldpx_in_i}, {ldpx_pre, ldpx_in_pre}, {ldpx_post, ldpx_in_post},
        };
        for (size_t i = 0; i < sizeof changed / sizeof *changed; i++) if (run == changed[i][0]) { run = changed[i][1]; break; }
    }
    op->d = made.d; op->n = made.n; op->m = made.m; op->a = made.a; op->i = made.i;
    atomic_store_explicit(&op->run, run, memory_order_release);
    return run;
}
