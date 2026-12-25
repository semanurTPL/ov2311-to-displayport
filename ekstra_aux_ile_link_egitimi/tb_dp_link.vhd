-- -----------------------------------------------------------------------------
-- tb_dp_link: dp_link_ctrl + dp_mvid_meter testi
-- DP TX IP'nin APB/AUX tarafi icin davranis modeli (kilavuzdaki register'lar) ve
-- basit bir monitor (sink) DPCD modeli:
--   - sink 4 hat / HBR / enhanced framing destekler, DPCD 1.2
--   - saat kurtarma ancak verici salinimi 2 olunca tamamlanir (sink 0x206/0x207'de
--     salinim 2 + on-vurgu 1 ister) -> ayar dongusu test edilir
--   - egitim sirasinda scrambler kapali olmali, IP egitim deseni DPCD ile ayni olmali
--   - ilk AUX okumasi DEFER ile cevaplanir (tekrar deneme testi)
--   - link kurulduktan sonra bir kez kilit kaybi (yeniden egitim beklenir),
--     sonra monitor cikarilip takilir (yeniden egitim beklenir)
-- Sonunda: link acik, 3 egitim, MSA tablosu IP'ye yazilmis, video acik, Mvid ~21845 (1280x1024@60, RBR).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.dp_cfg_pkg.all;

entity tb_dp_link is
end entity;

architecture sim of tb_dp_link is
    constant LANES : natural := 4;
    signal clk, rst : std_logic := '1';
    signal paddr : std_logic_vector(15 downto 0);
    signal psel, penable, pwrite, pready : std_logic := '0';
    signal pwdata, prdata : std_logic_vector(31 downto 0) := (others => '0');
    signal link_up, hpd_o : std_logic;
    signal err_code : std_logic_vector(3 downto 0);
    signal sink_rev : std_logic_vector(7 downto 0);
    signal lane_set : std_logic_vector(31 downto 0);
    signal cnt_train : unsigned(7 downto 0);
    signal hpd : std_logic := '0';
    signal force_loss : boolean := false;
    signal errors : natural := 0;
    -- IP register gozlemi
    type regs_t is array (0 to 16#3FF#) of std_logic_vector(31 downto 0);
    signal regs : regs_t := (others => (others => '0'));
    -- mvid
    signal vclk, dpclk : std_logic := '0';
    signal mvid : std_logic_vector(23 downto 0);
    signal mvalid : std_logic;
    signal done : boolean := false;
begin
    clk   <= not clk after 10 ns;                -- 50 MHz APB
    vclk  <= not vclk after 18519 ps;            -- 27 MHz (108 MHz / 4)
    dpclk <= not dpclk after 12346 ps;           -- 40.5 MHz (RBR)

    dut : entity work.dp_link_ctrl
        generic map (CLK_HZ => 50_000_000, LANES => LANES, LINK_BW => LINK_BW_RBR, SIM_DIV => 100)
        port map (clk => clk, rst => rst, paddr => paddr, psel => psel, penable => penable, pwrite => pwrite,
                  pwdata => pwdata, prdata => prdata, pready => pready, pslverr => "00",
                  link_up => link_up, hpd => hpd_o, err_code => err_code, sink_rev => sink_rev,
                  lane_set => lane_set, cnt_train => cnt_train);

    mv : entity work.dp_mvid_meter
        port map (vclk => vclk, vrst => rst, dpclk => dpclk, dprst => rst, mvid => mvid, valid => mvalid);

    -- ------------------------- IP + sink modeli -------------------------
    model : process(clk)
        type bytes_t is array (natural range <>) of std_logic_vector(7 downto 0);
        variable dpcd : bytes_t(0 to 16#7FF#) := (others => x"00");
        variable txq, rxq : bytes_t(0 to 31);
        variable ntx, nrx, rxp : natural := 0;
        variable busy : natural := 0;
        variable first_read : boolean := true;
        variable a : natural;
        variable w : std_logic_vector(31 downto 0);
        variable cmd : std_logic_vector(3 downto 0);
        variable n, addr : natural;
        variable intst : std_logic_vector(31 downto 0) := (others => '0');
        variable ok : boolean;
        variable loss_done : boolean := false;
        variable lset : std_logic_vector(7 downto 0);

        impure function cr_ok return boolean is
        begin
            for l in 0 to LANES - 1 loop
                if dpcd(16#103# + l)(1 downto 0) /= "10" then return false; end if;
            end loop;
            return true;
        end function;
    begin
        if rising_edge(clk) then
            pready <= '0';
            if busy = 0 then
                -- sink durumu (her saatte guncel)
                dpcd(16#000#) := x"12"; dpcd(16#001#) := x"0A"; dpcd(16#002#) := x"84"; dpcd(16#00E#) := x"00";
                if dpcd(16#102#)(1 downto 0) = "01" and regs(16#18# / 4) = x"00000001" and regs(16#10# / 4) = x"00000000"
                   and dpcd(16#102#)(5) = '1' then
                    if cr_ok then dpcd(16#202#) := x"11"; dpcd(16#203#) := x"11"; else dpcd(16#202#) := x"00"; dpcd(16#203#) := x"00"; end if;
                    dpcd(16#204#) := x"00"; dpcd(16#206#) := x"66"; dpcd(16#207#) := x"66";
                elsif dpcd(16#102#)(1 downto 0) = "10" and regs(16#18# / 4) = x"00000002" and regs(16#10# / 4) = x"00000000" then
                    if cr_ok then dpcd(16#202#) := x"77"; dpcd(16#203#) := x"77"; dpcd(16#204#) := x"01"; end if;
                elsif dpcd(16#102#)(1 downto 0) = "00" and dpcd(16#202#) = x"77" then
                    if force_loss and not loss_done then
                        dpcd(16#202#) := x"11"; dpcd(16#203#) := x"11"; dpcd(16#204#) := x"00"; loss_done := true;
                    end if;
                end if;
                if hpd = '0' then dpcd(16#202#) := x"00"; dpcd(16#203#) := x"00"; dpcd(16#204#) := x"00"; dpcd(16#102#) := x"00"; end if;
            end if;

            -- AUX islemi tamamlaniyor
            if busy > 0 then
                busy := busy - 1;
                if busy = 0 then
                    nrx := 0; rxp := 0;
                    w := regs(16#100# / 4); cmd := w(3 downto 0);
                    n := to_integer(unsigned(regs(16#108# / 4))) + 1;
                    addr := to_integer(unsigned(regs(16#104# / 4)));
                    if to_integer(unsigned(w(23 downto 16))) /= n or w(8) /= '1' then
                        report "MODEL HATA: AUX komut kelimesi " & to_hstring(w) severity error;
                    end if;
                    if hpd = '0' then
                        null;                                          -- cevap yok
                    elsif cmd = x"9" and first_read then
                        first_read := false; rxq(0) := x"20"; nrx := 1;  -- DEFER
                    elsif cmd = x"9" then
                        rxq(0) := x"00";
                        for i in 0 to n - 1 loop rxq(1 + i) := dpcd(addr + i); end loop;
                        nrx := n + 1;
                    elsif cmd = x"8" then
                        if ntx /= n then report "MODEL HATA: veri bayti sayisi " & integer'image(ntx) & " /= " & integer'image(n) severity error; end if;
                        for i in 0 to ntx - 1 loop dpcd(addr + i) := txq(i); end loop;
                        rxq(0) := x"00"; nrx := 1;
                    else
                        report "MODEL HATA: bilinmeyen AUX komutu" severity error;
                    end if;
                    ntx := 0;
                    if nrx > 0 then intst(1) := '1'; end if;
                end if;
            end if;

            -- APB slave (1 bekleme)
            if psel = '1' and penable = '1' and pready = '0' then
                pready <= '1';
                a := to_integer(unsigned(paddr));
                if pwrite = '1' then
                    if a = R_INT_STATUS then intst := intst and not pwdata;
                    elsif a = R_AUX_TXDATA then txq(ntx) := pwdata(7 downto 0); ntx := ntx + 1;
                    else
                        regs(a / 4) <= pwdata;
                        if a = R_AUX_CMD then
                            regs(a / 4) <= pwdata; busy := 40; intst(1) := '0';
                        end if;
                    end if;
                else
                    prdata <= (others => '0');
                    if a = R_HPD_STATUS then prdata(0) <= hpd;
                    elsif a = R_INT_STATUS then prdata <= intst;
                    elsif a = R_AUX_RXLEN then prdata <= std_logic_vector(to_unsigned(nrx, 32));
                    elsif a = R_AUX_RXDATA then
                        if rxp < nrx then prdata(7 downto 0) <= rxq(rxp); rxp := rxp + 1; end if;
                    else prdata <= regs(a / 4); end if;
                end if;
            end if;

            -- testin sonunda DPCD kontrolu icin disari ver
            if done then
                if dpcd(16#100#) /= x"06" then report "HATA: DPCD 0x100 = " & to_hstring(dpcd(16#100#)) severity error; end if;
                if dpcd(16#101#) /= x"84" then report "HATA: DPCD 0x101 = " & to_hstring(dpcd(16#101#)) severity error; end if;
                if dpcd(16#600#) /= x"01" then report "HATA: DPCD 0x600" severity error; end if;
                if dpcd(16#102#) /= x"00" then report "HATA: DPCD 0x102 egitim sonunda 0 degil" severity error; end if;
                for l in 0 to LANES - 1 loop
                    if dpcd(16#103# + l) /= x"0A" then report "HATA: lane set " & to_hstring(dpcd(16#103# + l)) severity error; end if;
                end loop;
            end if;
        end if;
    end process;

    stim : process
        variable e : natural := 0;
        constant ST : reg_table_t := stream_table(DISPLAY_TIMING, LANES, LINK_BW_RBR);
        variable mv_i : integer;
    begin
        wait for 100 ns; rst <= '0';
        wait for 200 us; hpd <= '1';
        wait until link_up = '1' for 30 ms;
        report "link 1: up=" & std_logic'image(link_up) & " t=" & time'image(now) & " egitim=" & integer'image(to_integer(cnt_train));
        if link_up /= '1' then e := e + 1; end if;
        force_loss <= true;
        wait until link_up = '0' for 20 ms;
        wait until link_up = '1' for 30 ms;
        report "link 2 (kilit kaybi sonrasi): up=" & std_logic'image(link_up) & " egitim=" & integer'image(to_integer(cnt_train));
        if link_up /= '1' or cnt_train /= 2 then e := e + 1; end if;
        wait for 1 ms; hpd <= '0';
        wait until link_up = '0' for 5 ms; wait for 10 us;
        report "monitor cikarildi: up=" & std_logic'image(link_up) & " video_en=" & to_hstring(regs(0));
        if link_up /= '0' or regs(0) /= x"00000000" then e := e + 1; end if;
        wait for 2 ms; hpd <= '1';
        wait until link_up = '1' for 30 ms;
        report "link 3 (yeniden takildi): up=" & std_logic'image(link_up) & " egitim=" & integer'image(to_integer(cnt_train));
        if link_up /= '1' or cnt_train /= 3 then e := e + 1; end if;
        wait for 1 ms;
        -- IP register'lari
        if regs(R_VIDEO_STREAM_EN / 4) /= x"00000001" then report "HATA: video_stream_enable" severity error; e := e + 1; end if;
        if regs(R_SCRAMBLER_EN / 4) /= x"00000001" then report "HATA: scrambler" severity error; e := e + 1; end if;
        if regs(R_LANE_NUMBER / 4) /= x"00000004" then report "HATA: lane_number" severity error; e := e + 1; end if;
        if regs(R_TRAINING_PAT / 4) /= x"00000000" then report "HATA: training_pattern" severity error; e := e + 1; end if;
        for i in ST'range loop
            if regs(ST(i).addr / 4) /= ST(i).data then
                report "HATA: MSA/link reg " & to_hstring(std_logic_vector(to_unsigned(ST(i).addr, 16))) severity error; e := e + 1;
            end if;
        end loop;
        if lane_set /= x"0A0A0A0A" then report "HATA: lane_set cikisi " & to_hstring(lane_set) severity error; e := e + 1; end if;
        if err_code /= x"0" or sink_rev /= x"12" then e := e + 1; end if;
        mv_i := to_integer(unsigned(mvid));
        report "Mvid = " & integer'image(mv_i) & " (beklenen ~21845), gecerli=" & std_logic'image(mvalid);
        if mvalid /= '1' or abs (mv_i - 21845) > 2 then e := e + 1; end if;
        done <= true; wait for 100 ns;
        if e = 0 then report "TB_DP_LINK: GECTI"; else report "TB_DP_LINK: BASARISIZ (" & integer'image(e) & ")"; end if;
        std.env.finish;
    end process;
end architecture;
