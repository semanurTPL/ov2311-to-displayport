-- -----------------------------------------------------------------------------
-- tb_top: uctan uca test
-- Kamera modeli: 2 hatli D-PHY/CSI-2 verici + PF_IOD_GENERIC_RX davranis modeli
--   - her hatta farkli bit kaymasi (IOD kelime siniri rastgele), hatlar arasi kayma
--   - LP-11 -> LP-01 -> LP-00 -> HS-zero -> 0xB8 -> veri -> HS-trail -> LP-11
--   - FS, embedded data (atlanmali), RAW10 satirlar, FE
--   - kare 1'de kirpma icindeki bir satir basliginda tek bit hata (ECC duzeltmeli),
--     kare 2'de kirpma disindaki bir satirda payload hatasi (CRC hatasi sayilmali)
-- Varsayilan kucuk boyut: sensor 64x40, kirpma 48x24, ekran 80x26 aktif.
-- PPC = 4 (DP TX arayuzu, varsayilan) veya 2 (even/odd); H degerleri saat cinsinden.
-- Kamera karesi ekrandan CAM_EXTRA rx saati uzun.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_top is
    generic (
        SW : natural := 64; SH : natural := 40;                              -- sensor
        XOG : natural := 2; WG : natural := 12; YO : natural := 8; CH : natural := 24;   -- kirpma
        PPC : natural := 4;
        H_ACT : natural := 20; H_FP : natural := 2; H_SYNC : natural := 2; H_BP : natural := 8;
        V_ACT : natural := 26; V_FP : natural := 2; V_SYNC : natural := 2; V_BP : natural := 2;
        IMGX : natural := 4; IMGY : natural := 1;
        SLOT : natural := 64;              -- kamera satir suresi (rx saati)
        FRAME_CLKS : natural := 3072;      -- ekran karesi (rx saati)
        CAM_EXTRA : natural := 40;         -- kamera karesi bu kadar uzun
        NFRAMES : natural := 8;
        PIX_HALF_PS : natural := 15000;     -- piksel saati yari periyodu
        FIFO_A : natural := 8;
        OFF0 : natural := 3; OFF1 : natural := 6; SKEW : natural := 2; NLP00 : natural := 2; NZERO : natural := 6; BADPREP : boolean := false
    );
end entity;

architecture sim of tb_top is
    -- testbench'in kendi (bagimsiz) ECC/CRC kopyasi
    function ecc_calc(d : std_logic_vector(23 downto 0)) return std_logic_vector is
        variable p : std_logic_vector(5 downto 0);
    begin
        p(0) := d(0) xor d(1) xor d(2) xor d(4) xor d(5) xor d(7) xor d(10) xor d(11) xor d(13) xor d(16) xor d(20) xor d(21) xor d(22) xor d(23);
        p(1) := d(0) xor d(1) xor d(3) xor d(4) xor d(6) xor d(8) xor d(10) xor d(12) xor d(14) xor d(17) xor d(20) xor d(21) xor d(22) xor d(23);
        p(2) := d(0) xor d(2) xor d(3) xor d(5) xor d(6) xor d(9) xor d(11) xor d(12) xor d(15) xor d(18) xor d(20) xor d(21) xor d(22);
        p(3) := d(1) xor d(2) xor d(3) xor d(7) xor d(8) xor d(9) xor d(13) xor d(14) xor d(15) xor d(19) xor d(20) xor d(21) xor d(23);
        p(4) := d(4) xor d(5) xor d(6) xor d(7) xor d(8) xor d(9) xor d(16) xor d(17) xor d(18) xor d(19) xor d(20) xor d(22) xor d(23);
        p(5) := d(10) xor d(11) xor d(12) xor d(13) xor d(14) xor d(15) xor d(16) xor d(17) xor d(18) xor d(19) xor d(21) xor d(22) xor d(23);
        return p;
    end function;

    function crc16_byte(c : std_logic_vector(15 downto 0); b : std_logic_vector(7 downto 0)) return std_logic_vector is
        variable t  : std_logic_vector(15 downto 0) := c;
        variable fb : std_logic;
    begin
        for i in 0 to 7 loop
            fb := b(i) xor t(0);
            t  := '0' & t(15 downto 1);
            if fb = '1' then t := t xor x"8408"; end if;
        end loop;
        return t;
    end function;
    signal rx_clk, pix_clk : std_logic := '0';
    signal rx_rst, pix_rst : std_logic := '1';
    signal l0_rxd, l1_rxd : std_logic_vector(7 downto 0) := (others => '0');
    signal l0p, l0n, l1p, l1n : std_logic := '1';
    signal hs, vs, de : std_logic;
    signal ep, op : std_logic_vector(23 downto 0);
    signal p4 : std_logic_vector(95 downto 0);
    signal pval4 : std_logic_vector(3 downto 0);
    signal dvs : std_logic;
    signal vs_pulses : natural := 0;
    signal c_eccc, c_ecce, c_crc, c_fr, c_se, c_rs, c_uf, c_hold : unsigned(15 downto 0);
    signal fovf, movf, lck : std_logic;
    signal rs_at_stop : unsigned(15 downto 0) := (others => '0');
    signal cam_done : boolean := false;
    signal mism, frames_checked : natural := 0;

    function pval(x, y, f : integer) return natural is
    begin
        return (x * 5 + y * 17 + f * 31) mod 1024;
    end function;
    function expected(xpx, yl, ff : integer) return natural is
    begin
        if yl >= IMGY and yl < IMGY + CH and xpx >= PPC * IMGX and xpx < PPC * IMGX + WG * 4 then
            return pval(xpx - PPC * IMGX + XOG * 4, yl - IMGY + YO, ff) / 4;
        end if;
        return 0;
    end function;
begin
    rx_clk  <= not rx_clk after 5 ns;
    pix_clk <= not pix_clk after PIX_HALF_PS * 1 ps;

    dut : entity work.csi2_rx_top
        generic map (OUT_PPC => PPC, X_OFF_G => XOG, W_G => WG, Y_OFF => YO, CROP_H => CH,
                     H_ACT => H_ACT, H_FP => H_FP, H_SYNC => H_SYNC, H_BP => H_BP,
                     V_ACT => V_ACT, V_FP => V_FP, V_SYNC => V_SYNC, V_BP => V_BP,
                     IMG_X => IMGX, IMG_Y => IMGY, FIFO_A => FIFO_A, START_LEVEL => 16)
        port map (rx_clk => rx_clk, rx_rst => rx_rst, l0_rxd => l0_rxd, l1_rxd => l1_rxd,
                  l0_lp_n => l0n, l1_lp_n => l1n,
                  pix_clk => pix_clk, pix_rst => pix_rst,
                  hsync => hs, vsync => vs, de => de, even_pix => ep, odd_pix => op,
                  dp_pixel_data => p4, dp_pixel_val => pval4, dp_vsync => dvs,
                  cnt_ecc_corrected => c_eccc, cnt_ecc_error => c_ecce, cnt_crc_error => c_crc,
                  cnt_frames => c_fr, cnt_sync_error => c_se, fifo_overflow => fovf, merger_overflow => movf,
                  out_locked => lck, cnt_resync => c_rs, cnt_underflow => c_uf, cnt_hold_lines => c_hold);

    -- ------------------------- kamera modeli -------------------------
    camera : process
        type bytes_t is array (natural range <>) of std_logic_vector(7 downto 0);
        type lps_t   is array (natural range <>) of std_logic_vector(1 downto 0);
        variable pkt : bytes_t(0 to 4095);
        variable plen : natural;
        variable s0, s1 : bytes_t(0 to 2047);
        variable lp0, lp1 : lps_t(0 to 2047);
        variable n0, n1 : natural;
        variable prev0, prev1 : std_logic_vector(7 downto 0) := (others => '0');
        variable clk_count : natural := 0;
        variable seed1, seed2 : positive := 11;
        variable t0 : natural;

        impure function rnd8 return std_logic_vector is
            variable r : real;
        begin
            uniform(seed1, seed2, r);
            return std_logic_vector(to_unsigned(integer(floor(r * 256.0)) mod 256, 8));
        end function;

        procedure set_hdr(dt : std_logic_vector(5 downto 0); val : natural; flipbit : integer) is
            variable h : std_logic_vector(23 downto 0);
        begin
            h := std_logic_vector(to_unsigned(val, 16)) & "00" & dt;
            pkt(3) := "00" & ecc_calc(h);
            if flipbit >= 0 then h(flipbit) := not h(flipbit); end if;
            pkt(0) := h(7 downto 0); pkt(1) := h(15 downto 8); pkt(2) := h(23 downto 16);
        end procedure;

        procedure build_short(dt : std_logic_vector(5 downto 0); val : natural) is
        begin
            set_hdr(dt, val, -1); plen := 4;
        end procedure;

        procedure build_line(dt : std_logic_vector(5 downto 0); y, f : natural; flipbit : integer; corrupt : boolean) is
            variable wc : natural;
            variable c : std_logic_vector(15 downto 0);
            variable p : natural;
            variable lo : std_logic_vector(7 downto 0);
        begin
            if dt = "101011" then wc := SW * 10 / 8; else wc := SW; end if;
            set_hdr(dt, wc, flipbit);
            if dt = "101011" then
                for g in 0 to SW / 4 - 1 loop
                    for i in 0 to 3 loop
                        p := pval(g * 4 + i, y, f);
                        pkt(4 + g * 5 + i) := std_logic_vector(to_unsigned(p / 4, 8));
                        lo(i * 2 + 1 downto i * 2) := std_logic_vector(to_unsigned(p mod 4, 2));
                    end loop;
                    pkt(4 + g * 5 + 4) := lo;
                end loop;
            else
                for i in 0 to wc - 1 loop pkt(4 + i) := std_logic_vector(to_unsigned(i mod 256, 8)) xor x"5A"; end loop;
            end if;
            c := x"FFFF";
            for i in 0 to wc - 1 loop c := crc16_byte(c, pkt(4 + i)); end loop;
            pkt(4 + wc) := c(7 downto 0); pkt(5 + wc) := c(15 downto 8);
            if corrupt then pkt(10) := pkt(10) xor x"10"; end if;     -- CRC'den sonra boz
            plen := wc + 6;
        end procedure;

        procedure put(lane, k : natural; b : std_logic_vector(7 downto 0); lp : std_logic_vector(1 downto 0)) is
        begin
            if lane = 0 then s0(k) := b; lp0(k) := lp; else s1(k) := b; lp1(k) := lp; end if;
        end procedure;

        procedure lane_seq(lane : natural) is
            variable k, nb, i : natural;
            variable last : std_logic_vector(7 downto 0) := x"00";
            variable trail : std_logic_vector(7 downto 0);
        begin
            k := 0;
            if lane = 1 then for j in 1 to SKEW loop put(1, k, rnd8, "11"); k := k + 1; end loop; end if;
            for j in 1 to 2 loop put(lane, k, rnd8, "11"); k := k + 1; end loop;
            for j in 1 to 2 loop put(lane, k, rnd8, "01"); k := k + 1; end loop;
            for j in 1 to NLP00 loop if BADPREP and j = NLP00 and lane < 2 then put(lane, k, x"B8", "00"); else put(lane, k, rnd8, "00"); end if; k := k + 1; end loop;
            for j in 1 to NZERO loop put(lane, k, x"00", "00"); k := k + 1; end loop;   -- HS-zero
            put(lane, k, x"B8", "00"); k := k + 1;                                  -- sync
            nb := 0; i := lane;
            while i < plen loop
                put(lane, k, pkt(i), "00"); last := pkt(i); k := k + 1; nb := nb + 1; i := i + 2;
            end loop;
            if last(7) = '1' then trail := x"00"; else trail := x"FF"; end if;
            for j in 1 to 2 + ((plen + 1) / 2 - nb) loop put(lane, k, trail, "00"); k := k + 1; end loop;  -- HS-trail
            if lane = 0 then for j in 1 to SKEW loop put(0, k, rnd8, "11"); k := k + 1; end loop; end if;
            put(lane, k, rnd8, "11"); k := k + 1;
            if lane = 0 then n0 := k; else n1 := k; end if;
        end procedure;

        -- IOD modeli: bit akisini OFF bit kaydirarak 8 bitlik kelime yap
        procedure drive_word(b0 : std_logic_vector(7 downto 0); p0 : std_logic_vector(1 downto 0);
                             b1 : std_logic_vector(7 downto 0); p1 : std_logic_vector(1 downto 0)) is
            variable w0, w1 : std_logic_vector(15 downto 0);
        begin
            wait until rising_edge(rx_clk); wait for 1 ns;
            w0 := b0 & prev0; w1 := b1 & prev1;
            l0_rxd <= w0(15 - OFF0 downto 8 - OFF0);
            l1_rxd <= w1(15 - OFF1 downto 8 - OFF1);
            l0p <= p0(1); l0n <= p0(0); l1p <= p1(1); l1n <= p1(0);
            prev0 := b0; prev1 := b1;
        end procedure;

        procedure idle_word is
        begin
            drive_word(rnd8, "11", rnd8, "11");
        end procedure;

        procedure send_packet_at(start_clk : natural) is
            variable n : natural;
            variable b0, b1 : std_logic_vector(7 downto 0);
            variable p0, p1 : std_logic_vector(1 downto 0);
        begin
            while clk_count < start_clk loop idle_word; clk_count := clk_count + 1; end loop;
            lane_seq(0); lane_seq(1);
            if n0 > n1 then n := n0; else n := n1; end if;
            assert n <= SLOT report "TB HATA: paket yuvaya sigmiyor" severity failure;
            for i in 0 to n - 1 loop
                if i < n0 then b0 := s0(i); p0 := lp0(i); else b0 := rnd8; p0 := "11"; end if;
                if i < n1 then b1 := s1(i); p1 := lp1(i); else b1 := rnd8; p1 := "11"; end if;
                drive_word(b0, p0, b1, p1);
                clk_count := clk_count + 1;
            end loop;
        end procedure;
        variable flip : integer;
    begin
        for i in 1 to 20 loop wait until rising_edge(rx_clk); end loop;
        rx_rst <= '0'; pix_rst <= '0';
        clk_count := 0;
        for f in 0 to NFRAMES - 1 loop
            t0 := 100 + f * (FRAME_CLKS + CAM_EXTRA);
            build_short("000000", f);                send_packet_at(t0);
            build_line("010010", 0, f, -1, false);   send_packet_at(t0 + SLOT);       -- embedded data
            for y in 0 to SH - 1 loop
                if f = 1 and y = YO + 4 then flip := 9; else flip := -1; end if;
                build_line("101011", y, f, flip, f = 2 and y = 2);
                send_packet_at(t0 + SLOT * (y + 2));
            end loop;
            build_short("000001", f);                send_packet_at(t0 + SLOT * (SH + 2));
        end loop;
        for i in 1 to SLOT loop idle_word; end loop;
        rs_at_stop <= c_rs;        -- kamera durduktan sonra kilidin birakilmasi beklenen davranis
        for i in 1 to FRAME_CLKS loop idle_word; end loop;
        cam_done <= true;
        wait;
    end process;

    -- ------------------------- cikis denetleyici -------------------------
    checker : process(pix_clk)
        variable px, ln, cur_f, pix_in_frame : integer := 0;
        variable de_d, vs_d : std_logic := '0';
        variable m, fc, nvp : natural := 0;
        variable ok : boolean;
        type g_t is array (0 to 3) of std_logic_vector(23 downto 0);
        variable g : g_t;
        variable e : natural;
    begin
        if rising_edge(pix_clk) then
            -- o saatin pikselleri (soldan saga)
            if PPC = 4 then
                for k in 0 to 3 loop g(k) := p4(95 - 24 * k downto 72 - 24 * k); end loop;
            else
                g(0) := ep; g(1) := op; g(2) := (others => '0'); g(3) := (others => '0');
            end if;
            if PPC = 4 then
                assert (pval4 = "1111" and de = '1') or (pval4 = "0000" and de = '0')
                    report "TB HATA: dp_pixel_val de ile uyumsuz" severity error;
                if dvs = '1' and vs = '0' then nvp := nvp + 1; end if;
            end if;
            if vs = '1' and vs_d = '0' then
                if pix_in_frame > 0 and cur_f >= 0 then fc := fc + 1; end if;
                ln := 0; pix_in_frame := 0; cur_f := -1;
            end if;
            if de = '1' and lck = '1' then
                if ln = IMGY and px = PPC * IMGX then
                    cur_f := -1;
                    for k in 0 to 39 loop
                        ok := true;
                        for i in 0 to PPC - 1 loop
                            if expected(px + i, ln, k) /= to_integer(unsigned(g(i)(7 downto 0))) then ok := false; end if;
                        end loop;
                        if cur_f < 0 and ok then cur_f := k; end if;
                    end loop;
                    if cur_f < 0 then m := m + 1; report "UYUMSUZ: kare numarasi bulunamadi"; end if;
                end if;
                if cur_f >= 0 then
                    for i in 0 to PPC - 1 loop
                        e := expected(px + i, ln, cur_f);
                        if g(i) /= std_logic_vector(to_unsigned(e, 8) & to_unsigned(e, 8) & to_unsigned(e, 8)) then
                            m := m + 1;
                            if m < 10 then
                                report "UYUMSUZ: f=" & integer'image(cur_f) & " y=" & integer'image(ln) & " x=" & integer'image(px + i) &
                                       " beklenen " & integer'image(e) & " gelen " & to_hstring(g(i));
                            end if;
                        end if;
                    end loop;
                    pix_in_frame := pix_in_frame + PPC;
                end if;
                px := px + PPC;
            end if;
            if de = '0' and de_d = '1' then px := 0; ln := ln + 1; end if;
            de_d := de; vs_d := vs;
            mism <= m; frames_checked <= fc; vs_pulses <= nvp;
        end if;
    end process;

    finish_check : process
        variable errs : natural := 0;
    begin
        wait until cam_done;
        wait for 1 ns;
        report "---- SONUC ----";
        report "kare (FE)        : " & integer'image(to_integer(c_fr)) & " (beklenen " & integer'image(NFRAMES) & ")";
        report "ECC duzeltilen   : " & integer'image(to_integer(c_eccc)) & " (beklenen 1)";
        report "ECC hatasi       : " & integer'image(to_integer(c_ecce)) & " (beklenen 0)";
        report "CRC hatasi       : " & integer'image(to_integer(c_crc)) & " (beklenen 1)";
        report "sync hatasi      : " & integer'image(to_integer(c_se));
        report "yeniden kilit    : " & integer'image(to_integer(rs_at_stop)) & " (kamera akarken), alt tasma " &
               integer'image(to_integer(c_uf)) & ", FIFO tasma " & std_logic'image(fovf) & ", merger tasma " & std_logic'image(movf);
        report "eklenen bos satir: " & integer'image(to_integer(c_hold));
        if PPC = 4 then report "DP vsync darbesi   : " & integer'image(vs_pulses) & " (VS oncesi beklenmeyen)"; end if;
        report "kontrol edilen ekran karesi: " & integer'image(frames_checked) & ", piksel uyumsuzlugu: " & integer'image(mism);
        if c_fr /= NFRAMES then errs := errs + 1; end if;
        if c_eccc /= 1 or c_ecce /= 0 or c_crc /= 1 or c_se /= 0 then errs := errs + 1; end if;
        if rs_at_stop /= 0 or c_uf /= 0 or fovf = '1' or movf = '1' then errs := errs + 1; end if;
        if mism /= 0 or vs_pulses /= 0 or frames_checked < NFRAMES - 2 + 0 then errs := errs + 1; end if;
        if errs = 0 then report "TB_TOP: GECTI"; else report "TB_TOP: BASARISIZ"; end if;
        std.env.finish;
    end process;
end architecture;
