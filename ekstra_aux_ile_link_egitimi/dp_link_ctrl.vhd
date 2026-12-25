-- -----------------------------------------------------------------------------
-- dp_link_ctrl
-- Microchip DisplayPort TX IP'sini islemcisiz (Mi-V yok) suren APB master.
-- Microchip referans tasariminda bu isi Mi-V firmware'i yapar; burada ayni akis
-- (UG DS50003523B, bolum 5.2) sabit bir yapilandirma icin VHDL durum makinesidir:
--   1. HPD bekle (hpd_status), 100 ms bekle
--   2. DPCD 0x000..0x00E oku (surum, max hiz, max hat, enhanced framing, AUX_RD_INTERVAL)
--   3. DPCD 0x600 = 1 (D0), IP lane_number, scrambler = 0, pre_train_table
--   4. DPCD 0x100/0x101 = hiz, hat sayisi (+enhanced framing)
--   5. Saat kurtarma: IP TPS1, DPCD 0x102 = 0x21, 0x202.. oku, sink'in istedigi
--      salinim / on-vurgu degerlerini 0x103..0x106'ya yaz, tekrarla
--   6. Esitleme: IP TPS2, DPCD 0x102 = 0x22, CR+EQ+sembol kilidi+hat hizasi bekle
--   7. DPCD 0x102 = 0, IP egitim = 0, stream_table (MSA + link zamanlama),
--      scrambler = 1, video_stream_enable = 1
--   8. Izleme: 10 ms'de bir HPD, 100 ms'de bir DPCD 0x202..0x204; kopma -> yeniden egitim
-- Hata olursa 1 s bekleyip bastan dener. err_code: 1 AUX cevap yok, 2 sink hizi
-- yetersiz, 3 sink hat sayisi yetersiz, 4 saat kurtarma basarisiz, 5 esitleme basarisiz.
-- lane_set: her hat icin DPCD TRAINING_LANEx_SET bayti (1:0 salinim, 4:3 on-vurgu);
-- istenirse PF_XCVR DRI ile verici surme seviyesine baglanabilir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dp_link_ctrl is
    generic (
        CLK_HZ  : natural := 100_000_000;
        LANES   : natural := 2;
        LINK_BW : std_logic_vector(7 downto 0) := x"0A";   -- 0x06 = 1.62 Gbps/hat, 0x0A = 2.7 Gbps/hat
        -- ekran zamanlamasi (piksel), varsayilan VESA 1280x1024@60
        H_ACT : natural := 1280; H_FP : natural := 48; H_SYNC : natural := 112; H_BP : natural := 248;
        V_ACT : natural := 1024; V_FP : natural := 1;  V_SYNC : natural := 3;   V_BP : natural := 38;
        HS_NEG : boolean := false; VS_NEG : boolean := false;
        PCLK_KHZ : natural := 108000;
        SIM_DIV : natural := 1             -- benzetimde bekleme surelerini kisaltmak icin
    );
    port (
        clk       : in  std_logic;
        rst       : in  std_logic;
        paddr     : out std_logic_vector(15 downto 0);
        psel      : out std_logic;
        penable   : out std_logic;
        pwrite    : out std_logic;
        pwdata    : out std_logic_vector(31 downto 0);
        prdata    : in  std_logic_vector(31 downto 0);
        pready    : in  std_logic;
        pslverr   : in  std_logic_vector(1 downto 0);
        link_up   : out std_logic;
        hpd       : out std_logic;
        err_code  : out std_logic_vector(3 downto 0);
        sink_rev  : out std_logic_vector(7 downto 0);
        lane_set  : out std_logic_vector(31 downto 0);
        cnt_train : out unsigned(7 downto 0)       -- kac kez egitim yapildi
    );
end entity;

architecture rtl of dp_link_ctrl is
    -- IP register'lari (APB bayt adresi)
    constant R_VIDEO_STREAM_EN : natural := 16#0000#;  -- [UG] 1 = video akisi acik
    constant R_LANE_NUMBER     : natural := 16#0008#;  -- [UG] aktif hat sayisi (1/2/4)
    constant R_SCRAMBLER_EN    : natural := 16#0010#;  -- [UG]
    constant R_TRAINING_PAT    : natural := 16#0018#;  -- [UG] 0 = yok, 1 = TPS1, 2 = TPS2 ...
    constant R_AUX_CMD         : natural := 16#0100#;  -- [UG] [23:16] bayt sayisi, [8] uzunluk gecerli, [3:0] komut
    constant R_AUX_ADDR        : natural := 16#0104#;  -- [UG]
    constant R_AUX_LEN         : natural := 16#0108#;  -- [UG] bayt sayisi - 1
    constant R_AUX_TXDATA      : natural := 16#010C#;  -- [UG] her yazma bir bayt
    constant R_AUX_RXDATA      : natural := 16#0124#;  -- [UG] her okuma bir bayt
    constant R_AUX_RXLEN       : natural := 16#012C#;  -- [UG] cevap uzunlugu (ilk bayt cevap kodu)
    constant R_HPD_STATUS      : natural := 16#0150#;  -- [UG] bit0 = HPD
    constant R_INT_MASK        : natural := 16#0184#;  -- [UG]
    constant R_INT_STATUS      : natural := 16#0188#;  -- [UG] bit1 AUX cevabi, bit3 HPD-IRQ, bit4 tak, bit5 cikar
    constant INT_W1C           : boolean := true;      -- [TAHMIN] int_status okunduktan sonra ayni degeri yazarak silinir

    -- AUX komutlari (DP standardi)
    constant AUX_NATIVE_WR : std_logic_vector(3 downto 0) := x"8";
    constant AUX_NATIVE_RD : std_logic_vector(3 downto 0) := x"9";

    -- link
    constant LINK_BW_RBR : std_logic_vector(7 downto 0) := x"06";   -- 1.62 Gbps/hat, DPCLK 40.5 MHz
    constant LINK_BW_HBR : std_logic_vector(7 downto 0) := x"0A";   -- 2.70 Gbps/hat, DPCLK 67.5 MHz

    -- video zamanlamasi (piksel cinsinden)
    type vtiming_t is record
        h_act, h_fp, h_sync, h_bp : natural;
        v_act, v_fp, v_sync, v_bp : natural;
        hs_neg, vs_neg : boolean;
        pclk_khz : natural;
    end record;

    constant NVID : natural := 32768;     -- asenkron modda Mvid = Nvid * f_piksel / f_link_sembol

    type reg_entry_t is record
        addr : natural;
        data : std_logic_vector(31 downto 0);
    end record;
    type reg_table_t is array (natural range <>) of reg_entry_t;

    constant TIMING : vtiming_t := (H_ACT, H_FP, H_SYNC, H_BP, V_ACT, V_FP, V_SYNC, V_BP, HS_NEG, VS_NEG, PCLK_KHZ);

    function u32(n : natural) return std_logic_vector is
    begin
        return std_logic_vector(to_unsigned(n, 32));
    end function;

    function dpclk_khz(bw : std_logic_vector(7 downto 0)) return natural is
    begin
        return to_integer(unsigned(bw)) * 27000 / 4;    -- 0x06 -> 40500, 0x0A -> 67500, 0x14 -> 135000
    end function;

    function pre_train_table(enh_framing : boolean) return reg_table_t is
        variable t : reg_table_t(0 to 0);
    begin
        -- [TAHMIN] cerceve (enhanced framing) kontrol register'i: adres kilavuzda yok.
        if enh_framing then t(0) := (16#0004#, u32(1)); else t(0) := (16#0004#, u32(0)); end if;
        return t;
    end function;

    function stream_table(t : vtiming_t; nl : natural; bw : std_logic_vector(7 downto 0)) return reg_table_t is
        variable r : reg_table_t(0 to 15);
        constant htot : natural := t.h_act + t.h_fp + t.h_sync + t.h_bp;
        constant vtot : natural := t.v_act + t.v_fp + t.v_sync + t.v_bp;
        constant dk   : natural := dpclk_khz(bw);
        variable hsp, vsp : natural;
        variable line_dp, hbl_dp, vbl_dp, tu_words : natural;
        variable mvid : natural;
    begin
        if t.hs_neg then hsp := 1; else hsp := 0; end if;
        if t.vs_neg then vsp := 1; else vsp := 0; end if;
        -- satir suresi DPCLK cinsinden: htot / f_pix * f_dpclk
        line_dp := (htot * dk + t.pclk_khz / 2) / t.pclk_khz;
        hbl_dp  := ((htot - t.h_act) * dk + t.pclk_khz / 2) / t.pclk_khz;
        vbl_dp  := (vtot - t.v_act) * line_dp;
        -- TU (64 sembol) basina hat basina gecerli veri sembolu = 64 * (f_pix*3 bayt/hat) / f_link_sembol
        --   f_link_sembol = 4 * dpclk; 4 sembol = 1 kelime
        tu_words := (64 * t.pclk_khz * 3 / nl + 4 * dk * 4 - 1) / (4 * dk * 4);
        mvid := natural(real(NVID) * real(t.pclk_khz) / real(4 * dk));
        -- MSA alanlari 0x00C0..0x00EC (12 register) [UG: aralik]; SIRA [TAHMIN]
        r(0)  := (16#00C0#, u32(htot));                         -- Htotal
        r(1)  := (16#00C4#, u32(vtot));                         -- Vtotal
        r(2)  := (16#00C8#, u32(t.h_sync + t.h_bp));            -- Hstart
        r(3)  := (16#00CC#, u32(t.v_sync + t.v_bp));            -- Vstart
        r(4)  := (16#00D0#, u32(hsp * 32768 + t.h_sync));       -- HSP | HSW
        r(5)  := (16#00D4#, u32(vsp * 32768 + t.v_sync));       -- VSP | VSW
        r(6)  := (16#00D8#, u32(t.h_act));                      -- Hwidth
        r(7)  := (16#00DC#, u32(t.v_act));                      -- Vheight
        r(8)  := (16#00E0#, x"00000020");                       -- MISC0: bit0=0 asenkron saat, RGB, VESA, 8 bpc (7:5=001)
        r(9)  := (16#00E4#, x"00000000");                       -- MISC1
        r(10) := (16#00E8#, u32(mvid));                         -- Mvid (asenkron modda ASYNC_MVID_I kullanilir)
        r(11) := (16#00EC#, u32(NVID));                         -- Nvid
        -- link zamanlama 0x00F0..0x00FC [UG: adlar ve adresler]; degerlerin anlami [TAHMIN]
        r(12) := (16#00F0#, u32(hbl_dp));                       -- hblank_dpclk
        r(13) := (16#00F4#, u32(vbl_dp));                       -- vblank_dpclk
        r(14) := (16#00F8#, u32(line_dp));                      -- line_dpclk
        r(15) := (16#00FC#, u32(tu_words));                     -- tu_fill_words
        return r;
    end function;
    type st_t is (S_BOOT, S_HPD_POLL, S_HPD_CHK, S_HPD_WAIT, S_CAPS, S_CAPS_CHK, S_PWR,
                  S_IP_LANES, S_IP_SCR0, S_PRE_TBL, S_LINKCFG,
                  S_CR_IP, S_CR_DPCD, S_CR_WAIT, S_CR_RD, S_CR_EVAL, S_CR_ADJ,
                  S_EQ_IP, S_EQ_DPCD, S_EQ_WAIT, S_EQ_RD, S_EQ_EVAL, S_EQ_ADJ,
                  S_END_DPCD, S_END_IP, S_STREAM_TBL, S_SCR_ON, S_VID_ON,
                  S_UP, S_UP_HPD, S_UP_HPD_CHK, S_UP_STAT, S_UP_STAT_CHK,
                  S_VID_OFF, S_FAIL,
                  XS_WDATA, XS_ADDR, XS_LEN, XS_CMD, XS_POLL, XS_POLL_CHK, XS_CLR, XS_RLEN, XS_RLEN_CHK, XS_RDATA, XS_RDATA_CHK, XS_EVAL, XS_RETRY,
                  A_SETUP, A_ACCESS, W_WAIT);
    signal st, aret, xret, wret, after_vid_off : st_t := S_BOOT;

    type bytes_t is array (0 to 15) of std_logic_vector(7 downto 0);
    signal wbuf, rbuf : bytes_t := (others => (others => '0'));
    type lanes_t is array (0 to 3) of std_logic_vector(7 downto 0);
    signal lset : lanes_t := (others => (others => '0'));

    -- APB
    signal a_addr  : natural range 0 to 65535 := 0;
    signal a_wr    : std_logic := '0';
    signal a_wdata : std_logic_vector(31 downto 0) := (others => '0');
    signal a_rdata : std_logic_vector(31 downto 0) := (others => '0');
    -- AUX
    signal x_cmd   : std_logic_vector(3 downto 0) := AUX_NATIVE_RD;
    signal x_addr  : natural range 0 to 16#FFFFF# := 0;
    signal x_len   : natural range 1 to 16 := 1;
    signal x_i     : natural range 0 to 16 := 0;
    signal x_rlen  : natural range 0 to 255 := 0;
    signal x_tries : natural range 0 to 15 := 0;
    signal x_poll  : natural := 0;
    signal x_code  : std_logic_vector(3 downto 0) := x"0";
    -- zamanlayici
    signal tmr     : natural := 0;
    -- egitim
    signal ti        : natural range 0 to 63 := 0;
    signal tries     : natural range 0 to 63 := 0;
    signal same_cnt  : natural range 0 to 7 := 0;
    signal enh       : std_logic := '0';
    signal rd_int    : natural range 0 to 255 := 0;
    signal mon_div   : natural range 0 to 15 := 0;
    signal up, hpd_r : std_logic := '0';
    signal err       : std_logic_vector(3 downto 0) := x"0";
    signal rev       : std_logic_vector(7 downto 0) := x"00";
    signal c_train   : unsigned(7 downto 0) := (others => '0');

    constant PRE_EN  : reg_table_t := pre_train_table(true);
    constant PRE_DIS : reg_table_t := pre_train_table(false);
    constant STREAM  : reg_table_t := stream_table(TIMING, LANES, LINK_BW);
    constant LANE_CNT_BITS : std_logic_vector(4 downto 0) := std_logic_vector(to_unsigned(LANES, 5));

    function us(n : natural) return natural is
        variable c : natural;
    begin
        c := (CLK_HZ / 1_000_000) * n / SIM_DIV;
        if c < 2 then c := 2; end if;
        return c;
    end function;

    -- sink isteginden TRAINING_LANEx_SET bayti
    function lane_byte(adj : std_logic_vector(3 downto 0)) return std_logic_vector is
        variable vs, pe : natural;
        variable b : std_logic_vector(7 downto 0) := x"00";
    begin
        vs := to_integer(unsigned(adj(1 downto 0)));
        pe := to_integer(unsigned(adj(3 downto 2)));
        if vs + pe > 3 then pe := 3 - vs; end if;
        b(1 downto 0) := std_logic_vector(to_unsigned(vs, 2));
        b(4 downto 3) := std_logic_vector(to_unsigned(pe, 2));
        if vs = 3 then b(2) := '1'; end if;     -- MAX_SWING_REACHED
        if pe = 3 then b(5) := '1'; end if;     -- MAX_PRE-EMPHASIS_REACHED
        return b;
    end function;

    function lane_stat(r : bytes_t; l : natural) return std_logic_vector is
    begin
        if l mod 2 = 0 then return r(l / 2)(3 downto 0); else return r(l / 2)(7 downto 4); end if;
    end function;
    function lane_adj(r : bytes_t; l : natural) return std_logic_vector is
    begin
        if l mod 2 = 0 then return r(4 + l / 2)(3 downto 0); else return r(4 + l / 2)(7 downto 4); end if;
    end function;
    function all_lanes(r : bytes_t; mask : std_logic_vector(3 downto 0)) return boolean is
    begin
        for l in 0 to LANES - 1 loop
            if (lane_stat(r, l) and mask) /= mask then return false; end if;
        end loop;
        return true;
    end function;
begin
    link_up <= up; hpd <= hpd_r; err_code <= err; sink_rev <= rev; cnt_train <= c_train;
    lane_set <= lset(3) & lset(2) & lset(1) & lset(0);

    process(clk)
        -- yardimcilar: alt programa git
        procedure apb(addr : natural; wr : std_logic; data : std_logic_vector(31 downto 0); ret : st_t) is
        begin
            a_addr <= addr; a_wr <= wr; a_wdata <= data; aret <= ret; st <= A_SETUP;
        end procedure;
        procedure apb_w(addr : natural; data : natural; ret : st_t) is
        begin
            apb(addr, '1', std_logic_vector(to_unsigned(data, 32)), ret);
        end procedure;
        procedure apb_r(addr : natural; ret : st_t) is
        begin
            apb(addr, '0', (others => '0'), ret);
        end procedure;
        procedure aux(cmd : std_logic_vector(3 downto 0); addr, len : natural; ret : st_t) is
        begin
            x_cmd <= cmd; x_addr <= addr; x_len <= len; xret <= ret; x_tries <= 0; x_i <= 0;
            if cmd = AUX_NATIVE_WR then st <= XS_WDATA; else st <= XS_ADDR; end if;
        end procedure;
        procedure delay(n : natural; ret : st_t) is
        begin
            tmr <= n; wret <= ret; st <= W_WAIT;
        end procedure;
        procedure fail(code : natural) is
        begin
            err <= std_logic_vector(to_unsigned(code, 4)); up <= '0';
            after_vid_off <= S_FAIL; st <= S_VID_OFF;
        end procedure;
        variable b : std_logic_vector(7 downto 0);
        variable ok : boolean;
        variable vs_now, vs_req : std_logic_vector(1 downto 0);
    begin
        if rising_edge(clk) then
            if rst = '1' then
                st <= S_BOOT; psel <= '0'; penable <= '0'; pwrite <= '0'; paddr <= (others => '0'); pwdata <= (others => '0');
                up <= '0'; hpd_r <= '0'; err <= x"0"; c_train <= (others => '0'); lset <= (others => (others => '0'));
                tmr <= 0;
            else
                case st is
                -- ------------------------------------------------ alt programlar
                when A_SETUP =>
                    paddr <= std_logic_vector(to_unsigned(a_addr, 16)); pwrite <= a_wr; pwdata <= a_wdata;
                    psel <= '1'; penable <= '0'; st <= A_ACCESS;
                when A_ACCESS =>
                    penable <= '1';
                    if penable = '1' and pready = '1' then
                        a_rdata <= prdata; psel <= '0'; penable <= '0'; st <= aret;
                    end if;
                when W_WAIT =>
                    if tmr <= 1 then st <= wret; else tmr <= tmr - 1; end if;

                -- AUX istegi: veri baytlari -> adres -> uzunluk -> komut -> cevap bekle
                when XS_WDATA =>
                    if x_i < x_len then
                        x_i <= x_i + 1; apb_w(R_AUX_TXDATA, to_integer(unsigned(wbuf(x_i))), XS_WDATA);
                    else
                        st <= XS_ADDR;
                    end if;
                when XS_ADDR => apb_w(R_AUX_ADDR, x_addr, XS_LEN);
                when XS_LEN  => apb_w(R_AUX_LEN, x_len - 1, XS_CMD);
                when XS_CMD  =>
                    x_poll <= 0;
                    apb(R_AUX_CMD, '1', x"00" & std_logic_vector(to_unsigned(x_len, 8)) & x"01" & x"0" & x_cmd, XS_POLL);
                when XS_POLL => apb_r(R_INT_STATUS, XS_POLL_CHK);
                when XS_POLL_CHK =>
                    if a_rdata(1) = '1' then
                        if INT_W1C then apb_w(R_INT_STATUS, 2, XS_RLEN); else st <= XS_RLEN; end if;
                    elsif x_poll >= us(2000) then
                        st <= XS_RETRY;                          -- cevap yok
                    else
                        x_poll <= x_poll + 4; st <= XS_POLL;     -- bir APB okumasi ~4 saat
                    end if;
                when XS_RLEN => apb_r(R_AUX_RXLEN, XS_RLEN_CHK);
                when XS_RLEN_CHK =>
                    x_rlen <= to_integer(unsigned(a_rdata(7 downto 0))); x_i <= 0;
                    if unsigned(a_rdata(7 downto 0)) = 0 then st <= XS_RETRY; else st <= XS_RDATA; end if;
                when XS_RDATA =>
                    if x_i < x_rlen then apb_r(R_AUX_RXDATA, XS_RDATA_CHK); else st <= XS_EVAL; end if;
                when XS_RDATA_CHK =>
                    if x_i = 0 then x_code <= a_rdata(7 downto 4);
                    elsif x_i <= 16 then rbuf(x_i - 1) <= a_rdata(7 downto 0); end if;
                    x_i <= x_i + 1; st <= XS_RDATA;
                when XS_EVAL =>
                    if x_code(1 downto 0) = "00" then st <= xret;           -- ACK
                    else st <= XS_RETRY; end if;                             -- NACK / DEFER
                when XS_RETRY =>
                    if x_tries >= 7 then
                        fail(1);
                    else
                        x_tries <= x_tries + 1; x_i <= 0;
                        if x_cmd = AUX_NATIVE_WR then delay(us(500), XS_WDATA); else delay(us(500), XS_ADDR); end if;
                    end if;

                -- ------------------------------------------------ ana akis
                when S_BOOT =>
                    up <= '0'; delay(us(1000), S_HPD_POLL);
                when S_HPD_POLL => apb_r(R_HPD_STATUS, S_HPD_CHK);
                when S_HPD_CHK =>
                    hpd_r <= a_rdata(0);
                    if a_rdata(0) = '1' then delay(us(100_000), S_HPD_WAIT);
                    else delay(us(1000), S_HPD_POLL); end if;
                when S_HPD_WAIT =>
                    c_train <= c_train + 1; tries <= 0; same_cnt <= 0;
                    lset <= (others => (others => '0'));
                    aux(AUX_NATIVE_RD, 16#00000#, 15, S_CAPS_CHK);
                when S_CAPS_CHK =>
                    rev <= rbuf(0); enh <= rbuf(2)(7); rd_int <= to_integer(unsigned(rbuf(14)));
                    if unsigned(rbuf(1)) < unsigned(LINK_BW) then fail(2);
                    elsif unsigned(rbuf(2)(4 downto 0)) < LANES then fail(3);
                    else wbuf(0) <= x"01"; aux(AUX_NATIVE_WR, 16#00600#, 1, S_PWR); end if;
                when S_PWR     => apb_w(R_LANE_NUMBER, LANES, S_IP_LANES);
                when S_IP_LANES => apb_w(R_SCRAMBLER_EN, 0, S_IP_SCR0);
                when S_IP_SCR0 => ti <= 0; st <= S_PRE_TBL;
                when S_PRE_TBL =>
                    if ti < PRE_EN'length then
                        ti <= ti + 1;
                        if enh = '1' then apb(PRE_EN(ti).addr, '1', PRE_EN(ti).data, S_PRE_TBL);
                        else apb(PRE_DIS(ti).addr, '1', PRE_DIS(ti).data, S_PRE_TBL); end if;
                    else
                        wbuf(0) <= LINK_BW; wbuf(1) <= enh & "00" & LANE_CNT_BITS;
                        aux(AUX_NATIVE_WR, 16#00100#, 2, S_LINKCFG);
                    end if;

                -- saat kurtarma (TPS1)
                when S_LINKCFG => apb_w(R_TRAINING_PAT, 1, S_CR_IP);
                when S_CR_IP =>
                    wbuf(0) <= x"21";
                    for l in 0 to 3 loop wbuf(1 + l) <= lset(l); end loop;
                    aux(AUX_NATIVE_WR, 16#00102#, 1 + LANES, S_CR_DPCD);
                when S_CR_DPCD | S_CR_ADJ => delay(us(100), S_CR_WAIT);
                when S_CR_WAIT => aux(AUX_NATIVE_RD, 16#00202#, 6, S_CR_EVAL);
                when S_CR_EVAL =>
                    if all_lanes(rbuf, "0001") then
                        tries <= 0; st <= S_EQ_IP;
                        apb_w(R_TRAINING_PAT, 2, S_EQ_IP);
                    else
                        ok := true;
                        for l in 0 to LANES - 1 loop
                            if lset(l)(2) = '1' then ok := false; end if;   -- en yuksek salinimda hala kilit yok
                        end loop;
                        vs_now := lset(0)(1 downto 0); vs_req := lane_adj(rbuf, 0)(1 downto 0);
                        if not ok or tries >= 31 or (vs_now = vs_req and same_cnt >= 4) then
                            fail(4);
                        else
                            if vs_now = vs_req then same_cnt <= same_cnt + 1; else same_cnt <= 0; end if;
                            tries <= tries + 1;
                            for l in 0 to 3 loop
                                if l < LANES then b := lane_byte(lane_adj(rbuf, l)); else b := x"00"; end if;
                                lset(l) <= b; wbuf(l) <= b;
                            end loop;
                            aux(AUX_NATIVE_WR, 16#00103#, LANES, S_CR_ADJ);
                        end if;
                    end if;

                -- esitleme (TPS2)
                when S_EQ_IP =>
                    wbuf(0) <= x"22";
                    for l in 0 to 3 loop wbuf(1 + l) <= lset(l); end loop;
                    aux(AUX_NATIVE_WR, 16#00102#, 1 + LANES, S_EQ_DPCD);
                when S_EQ_DPCD | S_EQ_ADJ =>
                    if rd_int = 0 then delay(us(400), S_EQ_WAIT); else delay(us(4000 * rd_int), S_EQ_WAIT); end if;
                when S_EQ_WAIT => aux(AUX_NATIVE_RD, 16#00202#, 6, S_EQ_EVAL);
                when S_EQ_EVAL =>
                    if not all_lanes(rbuf, "0001") then
                        fail(5);
                    elsif all_lanes(rbuf, "0111") and rbuf(2)(0) = '1' then
                        wbuf(0) <= x"00"; aux(AUX_NATIVE_WR, 16#00102#, 1, S_END_DPCD);
                    elsif tries >= 5 then
                        fail(5);
                    else
                        tries <= tries + 1;
                        for l in 0 to 3 loop
                            if l < LANES then b := lane_byte(lane_adj(rbuf, l)); else b := x"00"; end if;
                            lset(l) <= b; wbuf(l) <= b;
                        end loop;
                        aux(AUX_NATIVE_WR, 16#00103#, LANES, S_EQ_ADJ);
                    end if;

                -- video akisini ac
                when S_END_DPCD => apb_w(R_TRAINING_PAT, 0, S_END_IP);
                when S_END_IP => ti <= 0; st <= S_STREAM_TBL;
                when S_STREAM_TBL =>
                    if ti < STREAM'length then
                        ti <= ti + 1; apb(STREAM(ti).addr, '1', STREAM(ti).data, S_STREAM_TBL);
                    else
                        apb_w(R_SCRAMBLER_EN, 1, S_SCR_ON);
                    end if;
                when S_SCR_ON => apb_w(R_VIDEO_STREAM_EN, 1, S_VID_ON);
                when S_VID_ON => up <= '1'; err <= x"0"; mon_div <= 0; st <= S_UP;

                -- izleme
                when S_UP => delay(us(10_000), S_UP_HPD);
                when S_UP_HPD => apb_r(R_HPD_STATUS, S_UP_HPD_CHK);
                when S_UP_HPD_CHK =>
                    hpd_r <= a_rdata(0);
                    if a_rdata(0) = '0' then
                        up <= '0'; after_vid_off <= S_BOOT; st <= S_VID_OFF;      -- monitor cikarildi
                    elsif mon_div >= 9 then
                        mon_div <= 0; aux(AUX_NATIVE_RD, 16#00202#, 3, S_UP_STAT_CHK);
                    else
                        mon_div <= mon_div + 1; st <= S_UP;
                    end if;
                when S_UP_STAT_CHK =>
                    if all_lanes(rbuf, "0111") and rbuf(2)(0) = '1' then st <= S_UP;
                    else up <= '0'; after_vid_off <= S_HPD_WAIT; st <= S_VID_OFF; end if;   -- kilit koptu: yeniden egit
                when S_VID_OFF =>
                    up <= '0'; apb_w(R_VIDEO_STREAM_EN, 0, S_UP_STAT);
                when S_UP_STAT =>
                    st <= after_vid_off;
                when S_FAIL =>
                    delay(us(1_000_000), S_HPD_POLL);
                when others => st <= S_BOOT;
                end case;
            end if;
        end if;
    end process;
end architecture;
