-- -----------------------------------------------------------------------------
-- tb_system: TUM SISTEM testi (ov2311_dp_top)
--   - iki SN65DPHY440 retimer (I2C 0x6C, RSTN; biri kamera hattinda, biri kendi hattinda)
--     ve DS100BR111 (0x5B) modeli: tb/i2c_dev_model.vhd. Retimer resetteyken goruntu gelmez.
--   - OV2311 modeli: SCCB slave (chip ID 0x2311, register yazmalari) + MIPI verici.
--     Kamera ancak 0x0100 = 0x01 (streaming) yazilinca ve XSHUTDOWN = 1 iken goruntu yollar.
--   - DP TX IP modeli (tb/dp_transmitter_C0_stub.vhd): APB dizisi ve video girisi kontrolu.
--   - Senaryo: test_en = 1 -> sensor ayarlanir, DP dizisi calisir, goruntu ekrana gider
--              test_en = 0 -> sensor kapanir (XSHUTDOWN = 0), akis durur
--              test_en = 1 -> her sey bastan calisir
--   - Ekrana giden her piksel, sensorun yolladigi degerle karsilastirilir (1600x1300 -> 1280x1024).
-- Gercek saatler: 50 MHz, rx 100 MHz, piksel 27 MHz, DPCLK 67.5 MHz. Sure ~15 dk.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity tb_system is
    generic ( NFRAMES : natural := 2; EQ_ABSENT : boolean := false; LANE_SWAP : boolean := false );   -- EQ_ABSENT: DS100BR111 cevap vermiyor
end entity;

architecture sim of tb_system is
    constant SW : natural := 1600; constant SH : natural := 1300;
    constant XOG : natural := 40;  constant WG : natural := 320; constant YO : natural := 138; constant CH : natural := 1024;
    constant SLOT : natural := 1130;                 -- kamera satiri 11.3 us (rx saati)
    constant CAM_FRAME : natural := 1667880;         -- kamera karesi 16.679 ms (VTS 1476)
    constant OFF0 : natural := 5; constant OFF1 : natural := 2; constant SKEW : natural := 3;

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
    signal clk_50, rx_clk, pix_clk, dpclk : std_logic := '0';
    signal rst_n, test_en : std_logic := '0';
    signal l0_rxd, l1_rxd : std_logic_vector(7 downto 0) := (others => '0');
    signal l0p, l0n, l1p, l1n : std_logic := '1';
    signal cam_rst_n, scl, sda : std_logic;
    signal lane_data : std_logic_vector(63 downto 0);
    signal lane_k : std_logic_vector(7 downto 0);
    signal dp_rst_n, led_init, led_err, led_cam, led_lock, led_dp : std_logic;
    signal st_id, st_fr, st_crc, st_ecc, st_fix, st_sync, st_uf : std_logic_vector(15 downto 0);
    signal st_flags : std_logic_vector(7 downto 0);
    signal st_rt1, st_rt2, st_eq : std_logic_vector(15 downto 0);
    signal lane_out : std_logic_vector(63 downto 0);
    signal k_out    : std_logic_vector(7 downto 0);
    signal trn, xrn : std_logic;
    signal tpl : std_logic := '0';
    signal xr_early : std_logic := '0';
    signal rt1_rstn, rt2_rstn, rscl, rsda, escl, esda, rt1_ready, rt2_ready, cam_on : std_logic;
    signal rt1_nw, rt2_nw, eq_nw : natural;
    signal rg1, rg2, rge : std_logic_vector(2047 downto 0);
    function rg(v : std_logic_vector(2047 downto 0); a : natural) return std_logic_vector is
    begin return v(8 * a + 7 downto 8 * a); end function;
    function rt_ok(v : std_logic_vector(2047 downto 0)) return boolean is
    begin return rg(v, 9) = x"05" and rg(v, 10) = x"00" and rg(v, 11) = x"00" and rg(v, 14) = x"10"; end function;
    -- SCCB slave
    signal s_low, streaming : std_logic := '0';
    signal nwrites : natural := 0;
    -- denetleyici
    signal mism, checked, cam_frames : natural := 0;

    function pval(x, y, f : integer) return natural is
    begin
        return (x * 5 + y * 17 + f * 31) mod 1024;
    end function;
begin
    clk_50 <= not clk_50 after 10 ns;
    rx_clk  <= not rx_clk after 5 ns;
    pix_clk <= not pix_clk after 18519 ps;
    dpclk   <= not dpclk after 7407 ps;
    scl <= 'H'; sda <= 'H';                          -- kart pull-up'lari
    sda <= '0' when s_low = '1' else 'Z';
    rscl <= 'H'; rsda <= 'H'; rt1_rstn <= 'H'; rt2_rstn <= 'H';   -- pull-up'lar (RSTN ic pull-up)
    escl <= 'H'; esda <= 'H';
    -- LANE_SWAP testinde DP modeli hatlari geri cevirir (dogru calisirsa goruntu yine eslesir)
    lane_data <= lane_out(31 downto 0) & lane_out(63 downto 32) when LANE_SWAP else lane_out;
    lane_k    <= k_out(3 downto 0) & k_out(7 downto 4) when LANE_SWAP else k_out;
    tpl <= '1' after 2 ms;   -- referans saat gec geliyor: TX PLL 2 ms'de kilitlenir
    process begin wait for 1900 us; xr_early <= xrn; wait; end process;
    cam_on <= streaming and rt1_ready and rt2_ready;              -- goruntu iki retimer'dan gecer

    u_rt1 : entity work.i2c_dev_model generic map (DEV => 0, ADDR => "1101100")   -- kamera hattinda
        port map (scl => scl, sda => sda, rstn => rt1_rstn, ready => rt1_ready, nwrites => rt1_nw, regs_o => rg1);
    u_rt2 : entity work.i2c_dev_model generic map (DEV => 0, ADDR => "1101100")   -- kendi hattinda
        port map (scl => rscl, sda => rsda, rstn => rt2_rstn, ready => rt2_ready, nwrites => rt2_nw, regs_o => rg2);
    g_eq : if not EQ_ABSENT generate
        u_eq : entity work.i2c_dev_model generic map (DEV => 1, ADDR => "1011011")
            port map (scl => escl, sda => esda, rstn => '1', ready => open, nwrites => eq_nw, regs_o => rge);
    end generate;
    g_noeq : if EQ_ABSENT generate eq_nw <= 0; rge <= (others => '0'); end generate;

    dut : entity work.ov2311_dp_top
        generic map (SCCB_HZ => 400_000, SIM_DIV => 10, LANE_SWAP => LANE_SWAP)
        port map (clk_50 => clk_50, pix_clk => pix_clk, pll_lock => '1', rst_n => rst_n, test_en => test_en,
                  rx_clk => rx_clk, l0_rxd => l0_rxd, l1_rxd => l1_rxd, train_done0 => '1', train_done1 => '1', train_rst_n => trn,
                  l0_lp_n => l0n, l1_lp_n => l1n,
                  cam_rst_n => cam_rst_n, cam_scl => scl, cam_sda => sda,
                  rt1_rst_n => rt1_rstn, rt2_rst_n => rt2_rstn, rt2_scl => rscl, rt2_sda => rsda, eq_scl => escl, eq_sda => esda,
                  stat_rt1 => st_rt1, stat_rt2 => st_rt2, stat_eq => st_eq,
                  xcvr_init_done => '1', tx_pll_lock => tpl, xcvr_rst_n => xrn,
                  dpclk => dpclk, xcvr_ready => '1', dp_lane_data => lane_out, dp_lane_k => k_out, dp_rst_n => dp_rst_n,
                  led_init_done => led_init, led_error => led_err, led_camera => led_cam, led_display_lock => led_lock,
                  led_dp_on => led_dp,
                  stat_chip_id => st_id, stat_frames => st_fr, stat_crc_err => st_crc, stat_ecc_err => st_ecc,
                  stat_ecc_fix => st_fix, stat_sync_err => st_sync, stat_underflow => st_uf, stat_flags => st_flags);

    -- ------------------------- OV2311 SCCB slave -------------------------
    slave : process
        variable in_tx, rw, addr_ok : boolean := false;
        variable nbit, nbyte, nw : natural := 0;
        variable shr : std_logic_vector(7 downto 0) := (others => '0');
        variable ptr : unsigned(15 downto 0) := (others => '0');
        impure function rd(a : unsigned(15 downto 0)) return std_logic_vector is
        begin
            if a = x"300A" then return x"23"; elsif a = x"300B" then return x"11"; else return x"00"; end if;
        end function;
    begin
        wait on scl, sda, cam_rst_n;
        if cam_rst_n /= '1' then
            streaming <= '0'; in_tx := false; s_low <= '0';     -- XSHUTDOWN: sensor kapali
        elsif sda'event and to_x01(sda) = '0' and to_x01(scl) = '1' then
            in_tx := true; nbit := 0; nbyte := 0;
        elsif sda'event and to_x01(sda) = '1' and to_x01(scl) = '1' then
            in_tx := false;
        elsif scl'event and to_x01(scl) = '1' and in_tx then
            if nbit < 8 and not (nbyte > 0 and rw) then shr := shr(6 downto 0) & to_x01(sda); end if;
            nbit := nbit + 1;
        elsif scl'event and to_x01(scl) = '0' and in_tx then
            if nbit = 8 then
                if nbyte = 0 then
                    rw := shr(0) = '1'; addr_ok := shr(7 downto 1) = "1100000";
                elsif not rw and addr_ok then
                    if nbyte = 1 then ptr(15 downto 8) := unsigned(shr);
                    elsif nbyte = 2 then ptr(7 downto 0) := unsigned(shr);
                    else
                        nw := nw + 1; nwrites <= nw;
                        if ptr = x"0100" then streaming <= shr(0); end if;
                        ptr := ptr + 1;
                    end if;
                end if;
                nbyte := nbyte + 1;
                if not (rw and nbyte > 1) and addr_ok then s_low <= '1' after 300 ns; else s_low <= '0' after 300 ns; end if;
            elsif nbit = 9 then
                nbit := 0;
                if rw and nbyte = 1 and addr_ok then shr := rd(ptr); s_low <= not shr(7) after 300 ns;    -- okuma: ilk bit
                else s_low <= '0' after 300 ns; end if;
            elsif rw and nbyte >= 1 and nbit < 8 and addr_ok then
                s_low <= not shr(7 - nbit) after 300 ns;
            end if;
        end if;
    end process;

    -- ------------------------- OV2311 MIPI verici -------------------------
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
            for j in 1 to 2 loop put(lane, k, rnd8, "00"); k := k + 1; end loop;
            for j in 1 to 14 loop put(lane, k, x"00", "00"); k := k + 1; end loop;   -- HS-zero (2+14 kelime = 160 ns >= THS-PREPARE+THS-ZERO 157.5 ns)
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
        variable f : natural := 0;
    begin
        loop
            -- akis yokken LP-11
            while cam_on /= '1' loop idle_word; end loop;
            clk_count := 0;
            while cam_on = '1' loop
                t0 := 100 + (f mod 1000) * 0;   -- kare zamanlari asagida
                build_short("000000", f mod 40);          send_packet_at(clk_count + 100);
                t0 := clk_count;
                build_line("010010", 0, f mod 40, -1, false);  send_packet_at(t0 + SLOT);
                for y in 0 to SH - 1 loop
                    exit when cam_on /= '1';
                    build_line("101011", y, f mod 40, -1, false); send_packet_at(t0 + SLOT * (y + 2));
                end loop;
                build_short("000001", f mod 40);          send_packet_at(t0 + SLOT * (SH + 2));
                cam_frames <= cam_frames + 1; f := f + 1;
                while clk_count < t0 + CAM_FRAME - 100 and cam_on = '1' loop idle_word; clk_count := clk_count + 1; end loop;
            end loop;
        end loop;
    end process;

    -- ------------------------- ekran cikisi denetleyici -------------------------
    checker : process(pix_clk)
        alias pix is <<signal .tb_system.dut.pix : std_logic_vector(95 downto 0)>>;
        alias de  is <<signal .tb_system.dut.de  : std_logic>>;
        alias vs  is <<signal .tb_system.dut.vs  : std_logic>>;
        alias lk  is <<signal .tb_system.dut.u_cam.olock : std_logic>>;
        variable px, ln, cur_f, nimg : integer := 0;
        variable de_d, vs_d : std_logic := '0';
        variable m, c : natural := 0;
        variable ok : boolean;
        variable g : std_logic_vector(7 downto 0);
        impure function exp(x, y, ff : integer) return natural is
        begin
            return pval(x + XOG * 4, y + YO, ff) / 4;
        end function;
    begin
        if rising_edge(pix_clk) then
            if vs = '1' and vs_d = '0' then
                if nimg = 1280 * 1024 then c := c + 1; end if;
                ln := 0; nimg := 0; cur_f := -1;
            end if;
            if de = '1' and lk = '1' then
                if ln = 0 and px = 0 then
                    cur_f := -1;
                    for k in 0 to 39 loop
                        ok := true;
                        for i in 0 to 3 loop
                            if exp(i, 0, k) /= to_integer(unsigned(pix(95 - 24 * i downto 88 - 24 * i))) then ok := false; end if;
                        end loop;
                        if ok and cur_f < 0 then cur_f := k; end if;
                    end loop;
                end if;
                if cur_f >= 0 then
                    for i in 0 to 3 loop
                        g := std_logic_vector(to_unsigned(exp(px + i, ln, cur_f), 8));
                        if pix(95 - 24 * i downto 72 - 24 * i) /= g & g & g then
                            m := m + 1;
                            if m < 6 then report "UYUMSUZ y=" & integer'image(ln) & " x=" & integer'image(px + i); end if;
                        end if;
                    end loop;
                    nimg := nimg + 4;
                else
                    if px = 0 and ln = 0 then m := m + 1; report "UYUMSUZ: kare bulunamadi"; end if;
                end if;
                px := px + 4;
            end if;
            if de = '0' and de_d = '1' then px := 0; ln := ln + 1; end if;
            de_d := de; vs_d := vs;
            mism <= m; checked <= c;
        end if;
    end process;

    -- ------------------------- senaryo -------------------------
    stim : process
        alias seq_ok is <<signal .tb_system.dut.u_disp.u_dptx.seq_ok : boolean>>;
        alias good   is <<signal .tb_system.dut.u_disp.u_dptx.good_frames : natural>>;
        alias bad    is <<signal .tb_system.dut.u_disp.u_dptx.bad_frames : natural>>;
        alias tps1   is <<signal .tb_system.dut.u_disp.u_dptx.tps1_ns : natural>>;
        alias tps2   is <<signal .tb_system.dut.u_disp.u_dptx.tps2_ns : natural>>;
        alias htot   is <<signal .tb_system.dut.u_disp.u_dptx.msa_htotal : natural>>;
        alias vtot   is <<signal .tb_system.dut.u_disp.u_dptx.msa_vtotal : natural>>;
        alias hw     is <<signal .tb_system.dut.u_disp.u_dptx.msa_hwidth : natural>>;
        alias vh     is <<signal .tb_system.dut.u_disp.u_dptx.msa_vheight : natural>>;
        alias lanes  is <<signal .tb_system.dut.u_disp.u_dptx.lanes : natural>>;
        alias mvid   is <<signal .tb_system.dut.u_disp.u_dptx.mvid : natural>>;
        variable e : natural := 0;
        variable c0, g0, b0 : natural;
        procedure chk(cond : boolean; msg : string) is
        begin
            if cond then report "  OK    " & msg; else report "  HATA  " & msg; e := e + 1; end if;
        end procedure;
    begin
        wait for 1 us; rst_n <= '1'; wait for 10 us;
        chk(cam_rst_n = '0', "test_en = 0 iken sensor kapali (XSHUTDOWN = 0)");
        chk(rt1_rstn = '0' and rt2_rstn = '0', "test_en = 0 iken iki retimer resette (RSTN = 0)");
        chk(trn = '1', "training reseti (train_rst_n) rx_clk ile birakildi");
        if now < 2 ms then wait for 2 ms - now; end if;
        if xrn /= '1' then wait until xrn = '1' for 10 us; end if;
        chk(xr_early = '0' and xrn = '1', "transceiver reseti PLL kilidinden once 0, gec gelen kilitten sonra birakildi (" & std_logic'image(xr_early) & std_logic'image(xrn) & ")");

        report "== test_en = 1";
        test_en <= '1';
        wait until led_init = '1' for 80 ms;
        report "sensor ayari bitti: " & time'image(now) & ", chip ID " & to_hstring(st_id) & ", bayraklar " & to_string(st_flags);
        chk(led_init = '1' and led_err = '0', "sensor ayarlandi, hata yok");
        chk(st_rt1(3 downto 0) = "0001" and st_rt1(15 downto 8) = x"01", "retimer 1 (kamera hatti): ID 'DPHY100', hata yok, REV 0x01 (" & to_hstring(st_rt1) & ")");
        chk(st_rt2(3 downto 0) = "0001" and st_rt2(15 downto 8) = x"01", "retimer 2 (kendi hatti): ID 'DPHY100', hata yok, REV 0x01 (" & to_hstring(st_rt2) & ")");
        chk(rt1_nw = 4 and rt_ok(rg1) and rt2_nw = 4 and rt_ok(rg2), "iki retimer'a 4'er register yazildi (0x09=05, 0x0A=00, 0x0B=00, 0x0E=10)");
        if EQ_ABSENT then
            chk(st_eq(2) = '1' and st_eq(0) = '1', "DS100BR111 yok: stat_eq ACK hatasi gosteriyor (" & to_hstring(st_eq) & "), goruntu yolu devam ediyor");
        else
            chk(st_eq = x"6701", "DS100BR111: 0x51 = 0x67 okundu, hata yok (" & to_hstring(st_eq) & ")");
            chk(eq_nw = 7 and rg(rge, 6) = x"18" and rg(rge, 15) = x"01" and rg(rge, 22) = x"01" and rg(rge, 17) = x"82"
                and rg(rge, 24) = x"82" and rg(rge, 35) = x"0C" and rg(rge, 45) = x"AD",
                "DS100BR111: 7 register yazildi (0x06=18, EQ 0x0F/0x16=01, DEM 0x11/0x18=82, VOD 0x23=0C 0x2D=AD)");
        end if;
        chk(st_id = x"2311", "chip ID 0x2311 okundu");
        chk(nwrites = 158, "158 register yazildi (" & integer'image(nwrites) & ")");
        chk(streaming = '1', "sensor akisa gecti");
        chk(seq_ok and led_dp = '1', "DP dizisi: hat sayisi -> TPS1 -> TPS2 -> MSA -> scrambler -> video");
        chk(lanes = 2 and htot = 1688 and vtot = 1066 and hw = 1280 and vh = 1024, "DP: 2 hat, MSA 1688x1066 / 1280x1024");
        report "  TPS1 " & integer'image(tps1 / 1000) & " us, TPS2 " & integer'image(tps2 / 1000) & " us (SIM_DIV = 10 ile kisaltildi)";
        -- kilitlenmeden onceki serbest calisan yarim kare sayilmaz: ilk tam kareden sonra say
        wait until good > 0 for 100 ms;
        c0 := checked; g0 := good; b0 := bad;
        wait until checked >= c0 + NFRAMES for 150 ms;
        chk(checked >= c0 + NFRAMES, "ekrana " & integer'image(checked - c0) & " tam kare (1280x1024) dogru geldi");
        chk(good >= g0 + NFRAMES and bad = b0, "DP IP girisine " & integer'image(good - g0) & " kare x 1024 satir x 1280 piksel geldi");
        chk(mism = 0, "piksel uyumsuzlugu 0 (" & integer'image(mism) & ")");
        chk(led_lock = '1' and led_cam = led_cam, "ekran kameraya kilitli");
        report "  Mvid = " & integer'image(mvid) & " (beklenen ~13107 = 32768 x 108 MHz / (4 x 67.5 MHz), HBR)";
        chk(abs (mvid - 13107) <= 2, "Mvid olcumu");
        chk(st_crc = x"0000" and st_ecc = x"0000" and st_sync = x"0000" and st_uf = x"0000", "CRC/ECC/sync/alt tasma sayaclari 0");

        report "== test_en = 0";
        test_en <= '0'; wait for 100 us;
        chk(cam_rst_n = '0' and streaming = '0' and rt1_rstn = '0' and rt2_rstn = '0', "sensor ve iki retimer kapandi, akis durdu");

        report "== test_en = 1 (tekrar)";
        wait for 1 ms; test_en <= '1';
        wait until led_init = '1' for 80 ms;
        chk(led_init = '1' and st_id = x"2311" and streaming = '1' and st_rt1(3 downto 0) = "0001" and rt1_nw = 4 and st_rt2(3 downto 0) = "0001" and rt2_nw = 4, "iki retimer ve sensor tekrar ayarlandi");
        chk(seq_ok and led_dp = '1', "DP dizisi tekrar calisti");
        c0 := checked;
        wait until checked >= c0 + 1 for 100 ms;
        chk(checked >= c0 + 1 and mism = 0, "goruntu tekrar geldi, uyumsuzluk 0");

        if e = 0 then report "TB_SYSTEM: GECTI"; else report "TB_SYSTEM: BASARISIZ (" & integer'image(e) & " hata)"; end if;
        std.env.finish;
    end process;
end architecture;
