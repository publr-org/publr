//! How each language writes an amount of money, from CLDR 49.0.0
//! (`cldr-numbers-full`: each currency's `symbol`, and the `latn` number symbols,
//! minimum grouping digits and standard currency pattern). Written by
//! `scripts/cldr_money.zig`, which says how to run it again; not edited by hand.

pub const cldr_version = "49.0.0";

pub const Language = struct {
    /// Lowercase: `pl`, or a region that writes some symbols otherwise (`en-gb`).
    code: []const u8,
    /// `PLN=zł`, separated by `|` or a line break: each currency whose symbol is not its
    /// code. A region lists only what differs from its language, the code included.
    symbols: []const u8,
};

pub const languages = [_]Language{
    .{
        .code = "en",
        .symbols =
        \\AUD=A$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|PHP=₱|TWD=NT$|USD=$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "bg",
        .symbols =
        \\EUR=€|USD=щ.д.|XAF=FCFA|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "cs",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|CZK=Kč|EUR=€|GBP=£|HKD=HK$|JPY=JP¥|KRW=₩|MXN=MX$
        \\NZD=NZ$|TWD=NT$|USD=US$|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "da",
        .symbols =
        \\AUD=AU$|BRL=R$|CNY=CN¥|DKK=kr.|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=JP¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "de",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "el",
        .symbols =
        \\AUD=A$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=JP¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "es",
        .symbols =
        \\EUR=€|THB=฿|USD=US$|VND=₫|XCG=Cg.|XPF=CFPF
        ,
    },
    .{
        .code = "et",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "fi",
        .symbols =
        \\EUR=€|GBP=£|JPY=¥|USD=$|XAF=FCFA|XCG=Cg.|XOF=F CFA
        ,
    },
    .{
        .code = "fr",
        .symbols =
        \\ARS=$AR|AUD=$AU|BMD=$BM|BND=$BN|BRL=R$|BZD=$BZ|CAD=$CA|CLP=$CL|COP=$CO|EUR=€|FJD=$FJ
        \\FKP=£FK|GBP=£GB|GIP=£GI|ILS=₪|INR=₹|KRW=₩|LBP=£LB|MXN=$MX|NAD=$NA|NZD=$NZ
        \\SBD=$SB|SGD=$SG|SRD=$SR|TTD=$TT|USD=$US|UYU=$UY|VND=₫|WST=$WS|XAF=FCFA|XCG=Cg.
        \\XOF=F CFA|XPF=FCFP
        ,
    },
    .{
        .code = "hr",
        .symbols =
        \\EUR=€|XAF=FCFA|XCG=Cg.|XOF=F CFA
        ,
    },
    .{
        .code = "hu",
        .symbols =
        \\HUF=Ft|JPY=¥|XAF=FCFA|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "id",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|IDR=Rp|ILS=₪|INR=Rs|JPY=JP¥
        \\KRW=₩|MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=US$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.
        \\XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "it",
        .symbols =
        \\AUD=A$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|ILS=₪|NZD=NZ$|PHP=₱|THB=฿|XAF=FCFA|XCD=EC$
        \\XCG=Cf|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "lt",
        .symbols =
        \\EUR=€|XCG=Cg.
        ,
    },
    .{
        .code = "lv",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "nb",
        .symbols =
        \\EUR=€|GBP=£|NOK=kr|XCG=Cg.|XOF=F CFA
        ,
    },
    .{
        .code = "nl",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=C$|CNY=CN¥|EUR=€|FJD=FJ$|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=JP¥
        \\KRW=₩|MXN=MX$|NZD=NZ$|SBD=SI$|THB=฿|TWD=NT$|USD=US$|VND=₫|XAF=FCFA|XCD=EC$
        \\XCG=Cg.|XOF=F CFA|ZWG=ZiG
        ,
    },
    .{
        .code = "nn",
        .symbols =
        \\EUR=€|NOK=kr|XCG=Cg.|XOF=F CFA
        ,
    },
    .{
        .code = "no",
        .symbols =
        \\EUR=€|GBP=£|NOK=kr|XCG=Cg.|XOF=F CFA
        ,
    },
    .{
        .code = "pl",
        .symbols =
        \\BRL=R$|EUR=€|PLN=zł|XAF=FCFA|XCD=EC$|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "pt",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=JP¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=US$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "ro",
        .symbols =
        \\XAF=FCFA|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "ru",
        .symbols =
        \\AUD=A$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|RUB=₽|THB=฿|TMT=ТМТ|TWD=NT$|UAH=₴|USD=$|VND=₫|XAF=FCFA
        \\XCD=EC$|XCG=Cg|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "sk",
        .symbols =
        \\EUR=€|ILS=NIS|MXN=MX$|XAF=FCFA|XCD=EC$|XCG=Cg|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "sl",
        .symbols =
        \\CNY=CN¥|EUR=€|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩|USD=$|VND=₫|XAF=FCFA|XCG=Cg.
        \\XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "sr",
        .symbols =
        \\BAM=КМ|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|MXN=MX$
        \\TWD=NT$|USD=US$|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "sv",
        .symbols =
        \\BBD=Bds$|BMD=BM$|BRL=BR$|BSD=BS$|BZD=BZ$|CAD=CA$|DKK=Dkr|DOP=RD$|EGP=EG£|EUR=€
        \\ILS=₪|ISK=Ikr|JMD=JM$|MXN=MX$|NOK=Nkr|SEK=kr|USD=US$|XAF=FCFA|XCD=EC$|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "tr",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TRY=₺|TWD=NT$|USD=$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.
        \\XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "uk",
        .symbols =
        \\JPY=¥|UAH=₴|XAF=FCFA|XCG=Cg.|XOF=F CFA|XPF=CFPF
        ,
    },
    .{
        .code = "vi",
        .symbols =
        \\AUD=AU$|BRL=R$|CAD=CA$|CNY=CN¥|EUR=€|GBP=£|HKD=HK$|ILS=₪|INR=₹|JPY=¥|KRW=₩
        \\MXN=MX$|NZD=NZ$|THB=฿|TWD=NT$|USD=US$|VND=₫|XAF=FCFA|XCD=EC$|XCG=Cg.|XOF=F CFA
        \\XPF=CFPF
        ,
    },
    .{
        .code = "en-au",
        .symbols =
        \\AUD=$|BRL=BRL|CAD=CAD|CNY=CNY|EUR=EUR|GBP=GBP|HKD=HKD|ILS=ILS|INR=INR|JPY=JPY|KRW=KRW
        \\MXN=MXN|NZD=NZD|PHP=PHP|SCR=Rs|TWD=TWD|USD=USD|VND=VND|XAF=XAF|XCD=XCD|XOF=XOF|XPF=CFP
        ,
    },
    .{
        .code = "en-ca",
        .symbols =
        \\CAD=$|JPY=JP¥|USD=US$|XCG=Cg
        ,
    },
    .{
        .code = "en-gb",
        .symbols =
        \\JPY=JP¥|USD=US$
        ,
    },
    .{
        .code = "en-ie",
        .symbols =
        \\JPY=JP¥|USD=US$
        ,
    },
    .{
        .code = "en-in",
        .symbols =
        \\JPY=JP¥
        ,
    },
    .{
        .code = "en-nz",
        .symbols =
        \\JPY=JP¥|NZD=$|USD=US$
        ,
    },
    .{
        .code = "es-mx",
        .symbols =
        \\EUR=EUR|MRU=UM|MXN=$|THB=THB|USD=USD|VND=VND
        ,
    },
    .{
        .code = "fr-ca",
        .symbols =
        \\ARS=ARS|AUD=$ AU|BMD=BMD|BND=BND|BZD=BZD|CAD=$|CLP=CLP|CNY=CN¥|COP=COP|FJD=FJD
        \\FKP=FKP|GBP=£|GIP=GIP|HKD=$ HK|ILS=ILS|INR=INR|JPY=¥|KRW=KRW|LBP=LBP|MXN=MXN|NAD=NAD
        \\NZD=$ NZ|SBD=SBD|SGD=$ SG|SRD=SRD|TTD=TTD|USD=$ US|UYU=UYU|VND=VND|WST=WST|XAF=XAF
        \\XOF=XOF|XPF=XPF
        ,
    },
    .{
        .code = "pt-br",
        .symbols = "",
    },
};

/// How a language writes an amount: its separators, how it groups digits, its minus sign
/// and where the symbol goes.
pub const Way = struct {
    /// Lowercase: `pl`, or a region (`en-in`, `pt-br`).
    code: []const u8,
    decimal: []const u8,
    /// Between groups of digits: `,` in English, a no-break space in Polish.
    group: []const u8,
    minus: []const u8,
    /// The digits in the group next to the decimal separator, and in each one before it:
    /// 3 and 3 (`12,345,678`), 3 and 2 in Indian English (`1,23,45,678`).
    group_first: u8,
    group_rest: u8,
    /// CLDR's minimum grouping digits: with 2, `1234` stays whole and `12 345` is grouped.
    group_min: u8,
    /// The standard currency pattern: `{symbol}{amount}`, `{amount}\u{a0}{symbol}`.
    positive: []const u8,
    /// A negative amount's pattern, `{minus}` where the sign goes; empty: the minus sign
    /// before the positive one.
    negative: []const u8,
};

pub const ways = [_]Way{
    .{
        .code = "en",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "bg",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "cs",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "da",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "de",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "el",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "es",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "et",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "fi",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "fr",
        .decimal = ",",
        .group = "\u{202f}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "hr",
        .decimal = ",",
        .group = ".",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "hu",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "id",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "it",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "lt",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "lv",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "nb",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "nl",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}\u{a0}{amount}",
        .negative = "{symbol}\u{a0}{minus}{amount}",
    },
    .{
        .code = "nn",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "no",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "pl",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "pt",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "ro",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "ru",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "sk",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "sl",
        .decimal = ",",
        .group = ".",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 2,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "sr",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "sv",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "\u{2212}",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "tr",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "uk",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "vi",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "en-au",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "en-ca",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "en-gb",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "en-ie",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "en-in",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 2,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "en-nz",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "es-mx",
        .decimal = ".",
        .group = ",",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}{amount}",
        .negative = "",
    },
    .{
        .code = "fr-ca",
        .decimal = ",",
        .group = "\u{a0}",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{amount}\u{a0}{symbol}",
        .negative = "",
    },
    .{
        .code = "pt-br",
        .decimal = ",",
        .group = ".",
        .minus = "-",
        .group_first = 3,
        .group_rest = 3,
        .group_min = 1,
        .positive = "{symbol}\u{a0}{amount}",
        .negative = "",
    },
};
