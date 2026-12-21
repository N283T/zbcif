//! Periodic table element enum (Z = 0..118), symbol lookup, VdW radii, and IUPAC 2021 masses.
//!
//! Provenance:
//! - Merged from zsasa/src/element.zig @ 5802283 (`fromSymbolExact`) and
//!   ztraj/src/element.zig @ 6a9780c (`mass()` IUPAC 2021 table).

const std = @import("std");

pub const Element = enum(u8) {
    X = 0,
    H = 1,
    He = 2,
    Li = 3,
    Be = 4,
    B = 5,
    C = 6,
    N = 7,
    O = 8,
    F = 9,
    Ne = 10,
    Na = 11,
    Mg = 12,
    Al = 13,
    Si = 14,
    P = 15,
    S = 16,
    Cl = 17,
    Ar = 18,
    K = 19,
    Ca = 20,
    Sc = 21,
    Ti = 22,
    V = 23,
    Cr = 24,
    Mn = 25,
    Fe = 26,
    Co = 27,
    Ni = 28,
    Cu = 29,
    Zn = 30,
    Ga = 31,
    Ge = 32,
    As = 33,
    Se = 34,
    Br = 35,
    Kr = 36,
    Rb = 37,
    Sr = 38,
    Y = 39,
    Zr = 40,
    Nb = 41,
    Mo = 42,
    Tc = 43,
    Ru = 44,
    Rh = 45,
    Pd = 46,
    Ag = 47,
    Cd = 48,
    In = 49,
    Sn = 50,
    Sb = 51,
    Te = 52,
    I = 53,
    Xe = 54,
    Cs = 55,
    Ba = 56,
    La = 57,
    Ce = 58,
    Pr = 59,
    Nd = 60,
    Pm = 61,
    Sm = 62,
    Eu = 63,
    Gd = 64,
    Tb = 65,
    Dy = 66,
    Ho = 67,
    Er = 68,
    Tm = 69,
    Yb = 70,
    Lu = 71,
    Hf = 72,
    Ta = 73,
    W = 74,
    Re = 75,
    Os = 76,
    Ir = 77,
    Pt = 78,
    Au = 79,
    Hg = 80,
    Tl = 81,
    Pb = 82,
    Bi = 83,
    Po = 84,
    At = 85,
    Rn = 86,
    Fr = 87,
    Ra = 88,
    Ac = 89,
    Th = 90,
    Pa = 91,
    U = 92,
    Np = 93,
    Pu = 94,
    Am = 95,
    Cm = 96,
    Bk = 97,
    Cf = 98,
    Es = 99,
    Fm = 100,
    Md = 101,
    No = 102,
    Lr = 103,
    Rf = 104,
    Db = 105,
    Sg = 106,
    Bh = 107,
    Hs = 108,
    Mt = 109,
    Ds = 110,
    Rg = 111,
    Cn = 112,
    Nh = 113,
    Fl = 114,
    Mc = 115,
    Lv = 116,
    Ts = 117,
    Og = 118,

    pub fn atomicNumber(self: Element) u8 {
        return @backingInt(self);
    }

    pub fn symbol(self: Element) []const u8 {
        return element_names[@backingInt(self)];
    }

    pub fn vdwRadius(self: Element) f64 {
        return vdw_radii[@backingInt(self)];
    }

    pub fn mass(self: Element) f64 {
        return atomic_masses[@backingInt(self)];
    }

    pub fn isBiological(self: Element) bool {
        return switch (self) {
            .H, .C, .N, .O, .P, .S => true,
            .Na, .Mg, .K, .Ca, .Mn, .Fe, .Co, .Ni, .Cu, .Zn => true,
            .Se, .I => true,
            else => false,
        };
    }
};

pub fn fromAtomicNumber(n: u8) Element {
    if (n > 118) return .X;
    return @fromBackingInt(@intCast(n));
}

pub fn fromSymbol(symbol_str: []const u8) Element {
    const trimmed = std.mem.trim(u8, symbol_str, " ");
    if (trimmed.len == 0) return .X;
    var upper: [2]u8 = .{ std.ascii.toUpper(trimmed[0]), 0 };
    if (trimmed.len > 1 and std.ascii.isAlphabetic(trimmed[1])) {
        upper[1] = std.ascii.toUpper(trimmed[1]);
    }
    if (upper[1] == 0) return singleLetterElement(upper[0]);
    for (element_names_upper, 0..) |name, i| {
        if (name.len == 2 and name[0] == upper[0] and name[1] == upper[1]) {
            return @fromBackingInt(@intCast(i));
        }
    }
    return singleLetterElement(upper[0]);
}

pub fn fromSymbolExact(symbol_str: []const u8) ?Element {
    if (symbol_str.len == 1) {
        const el = singleLetterElement(std.ascii.toUpper(symbol_str[0]));
        return if (el == .X) null else el;
    }
    if (symbol_str.len != 2) return null;
    const upper = [2]u8{ std.ascii.toUpper(symbol_str[0]), std.ascii.toUpper(symbol_str[1]) };
    for (element_names_upper, 0..) |name, i| {
        if (name.len == 2 and name[0] == upper[0] and name[1] == upper[1]) {
            return @fromBackingInt(@intCast(i));
        }
    }
    return null;
}

fn singleLetterElement(c: u8) Element {
    return switch (c) {
        'H' => .H,
        'B' => .B,
        'C' => .C,
        'N' => .N,
        'O' => .O,
        'F' => .F,
        'P' => .P,
        'S' => .S,
        'K' => .K,
        'V' => .V,
        'Y' => .Y,
        'I' => .I,
        'W' => .W,
        'U' => .U,
        else => .X,
    };
}

const element_names = [_][]const u8{
    "X",  "H",  "He", "Li", "Be", "B",  "C",  "N",  "O",  "F",  "Ne",
    "Na", "Mg", "Al", "Si", "P",  "S",  "Cl", "Ar", "K",  "Ca", "Sc",
    "Ti", "V",  "Cr", "Mn", "Fe", "Co", "Ni", "Cu", "Zn", "Ga", "Ge",
    "As", "Se", "Br", "Kr", "Rb", "Sr", "Y",  "Zr", "Nb", "Mo", "Tc",
    "Ru", "Rh", "Pd", "Ag", "Cd", "In", "Sn", "Sb", "Te", "I",  "Xe",
    "Cs", "Ba", "La", "Ce", "Pr", "Nd", "Pm", "Sm", "Eu", "Gd", "Tb",
    "Dy", "Ho", "Er", "Tm", "Yb", "Lu", "Hf", "Ta", "W",  "Re", "Os",
    "Ir", "Pt", "Au", "Hg", "Tl", "Pb", "Bi", "Po", "At", "Rn", "Fr",
    "Ra", "Ac", "Th", "Pa", "U",  "Np", "Pu", "Am", "Cm", "Bk", "Cf",
    "Es", "Fm", "Md", "No", "Lr", "Rf", "Db", "Sg", "Bh", "Hs", "Mt",
    "Ds", "Rg", "Cn", "Nh", "Fl", "Mc", "Lv", "Ts", "Og",
};

const element_names_upper = [_][]const u8{
    "X",  "H",  "HE", "LI", "BE", "B",  "C",  "N",  "O",  "F",  "NE",
    "NA", "MG", "AL", "SI", "P",  "S",  "CL", "AR", "K",  "CA", "SC",
    "TI", "V",  "CR", "MN", "FE", "CO", "NI", "CU", "ZN", "GA", "GE",
    "AS", "SE", "BR", "KR", "RB", "SR", "Y",  "ZR", "NB", "MO", "TC",
    "RU", "RH", "PD", "AG", "CD", "IN", "SN", "SB", "TE", "I",  "XE",
    "CS", "BA", "LA", "CE", "PR", "ND", "PM", "SM", "EU", "GD", "TB",
    "DY", "HO", "ER", "TM", "YB", "LU", "HF", "TA", "W",  "RE", "OS",
    "IR", "PT", "AU", "HG", "TL", "PB", "BI", "PO", "AT", "RN", "FR",
    "RA", "AC", "TH", "PA", "U",  "NP", "PU", "AM", "CM", "BK", "CF",
    "ES", "FM", "MD", "NO", "LR", "RF", "DB", "SG", "BH", "HS", "MT",
    "DS", "RG", "CN", "NH", "FL", "MC", "LV", "TS", "OG",
};

const vdw_radii = [_]f64{
    1.00, 1.20, 1.40, 1.82, 1.53, 1.92, 1.70, 1.55, 1.52, 1.47, 1.54,
    2.27, 1.73, 1.84, 2.10, 1.80, 1.80, 1.75, 1.88, 2.75, 2.31, 2.11,
    1.95, 1.92, 1.85, 1.80, 1.75, 1.70, 1.63, 1.40, 1.39, 1.87, 2.11,
    1.85, 1.90, 1.85, 2.02, 3.03, 2.49, 2.19, 1.86, 2.07, 2.09, 2.09,
    2.07, 1.95, 1.63, 1.72, 1.58, 1.93, 2.17, 2.06, 2.06, 1.98, 2.16,
    3.43, 2.68, 2.40, 2.35, 2.39, 2.29, 2.36, 2.29, 2.33, 2.37, 2.21,
    2.29, 2.16, 2.35, 2.27, 2.42, 2.21, 2.12, 2.17, 2.10, 2.17, 2.16,
    2.02, 1.75, 1.66, 1.55, 1.96, 2.02, 2.07, 1.97, 2.02, 2.20, 3.48,
    2.83, 2.47, 2.37, 2.43, 1.86, 2.39, 2.43, 2.44, 2.45, 2.44, 2.45,
    2.45, 2.45, 2.46, 2.46, 2.46, 1.00, 1.00, 1.00, 1.00, 1.00, 1.00,
    1.00, 1.00, 1.00, 1.00, 1.00, 1.00, 1.00, 1.00, 1.00,
};

const atomic_masses = [_]f64{
    0.000,   1.008,   4.003,   6.941,   9.012,   10.811,  12.011,  14.007,  15.999,  18.998,  20.180,
    22.990,  24.305,  26.982,  28.086,  30.974,  32.060,  35.450,  39.948,  39.098,  40.078,  44.956,
    47.867,  50.942,  51.996,  54.938,  55.845,  58.933,  58.693,  63.546,  65.380,  69.723,  72.630,
    74.922,  78.971,  79.904,  83.798,  85.468,  87.620,  88.906,  91.224,  92.906,  95.950,  97.000,
    101.070, 102.906, 106.420, 107.868, 112.411, 114.818, 118.710, 121.760, 127.600, 126.904, 131.293,
    132.905, 137.327, 138.905, 140.116, 140.908, 144.242, 145.000, 150.360, 151.964, 157.250, 158.925,
    162.500, 164.930, 167.259, 168.934, 173.045, 174.967, 178.490, 180.948, 183.840, 186.207, 190.230,
    192.217, 195.084, 196.967, 200.592, 204.383, 207.200, 208.980, 209.000, 210.000, 222.000, 223.000,
    226.000, 227.000, 232.038, 231.036, 238.029, 237.000, 244.000, 243.000, 247.000, 247.000, 251.000,
    252.000, 257.000, 258.000, 259.000, 266.000, 267.000, 268.000, 269.000, 270.000, 269.000, 278.000,
    281.000, 282.000, 285.000, 286.000, 289.000, 290.000, 293.000, 294.000, 294.000,
};

test "Element merged zsasa + ztraj API" {
    try std.testing.expectEqual(Element.Ca, fromSymbol("Ca"));
    try std.testing.expectEqual(@as(?Element, .Ca), fromSymbolExact("Ca"));
    try std.testing.expectEqual(@as(?Element, null), fromSymbolExact("C1"));
    try std.testing.expectApproxEqAbs(@as(f64, 12.011), Element.C.mass(), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.70), Element.C.vdwRadius(), 1e-6);
}
