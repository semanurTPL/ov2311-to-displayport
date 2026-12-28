-- -----------------------------------------------------------------------------
-- dp_transmitter_C0 (YALNIZ BENZETIM MODELI) - Libero projesine EKLEMEYIN.
-- Libero'da gercek IP, Catalog'dan "dp_transmitter_C0" adiyla uretilir.
-- Bu model: APB yazmalarini kaydeder ve dp_noaux_ctrl dizisini kontrol eder
-- (seq_ok), video girisini sayar (her VSYNC darbesi arasinda kac satir / kac
-- gecerli 4-piksel kelimesi geldigi -> good_frames).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dp_transmitter_C0 is
    port (                                  -- IP 2.1.0 port listesi (Verilog'daki gibi kucuk harf)
        async_mvid_i : in std_logic_vector(23 downto 0);
        aux_clk_i, aux_rst_n_i, aux_rx_io_i, dpclk_i, dprst_n_i, hpd_i, hsync_i : in std_logic;
        paddr_i : in std_logic_vector(15 downto 0); pclk_i, penable_i : in std_logic;
        pixel_data_i : in std_logic_vector(95 downto 0); pixel_val_i : in std_logic;
        prst_n_i, psel_i : in std_logic; pwdata_i : in std_logic_vector(31 downto 0); pwrite_i : in std_logic;
        vclk_i, vrst_n_i, vsync_i : in std_logic;
        aux_tx_en_o, aux_tx_io_o : out std_logic;
        dp_lane_data_o : out std_logic_vector(63 downto 0); dp_lane_k_o : out std_logic_vector(7 downto 0);
        int_o : out std_logic; prdata_o : out std_logic_vector(31 downto 0); pready_o : out std_logic;
        pslverr_o : out std_logic_vector(1 downto 0));
end entity;

architecture model of dp_transmitter_C0 is
    signal seq_ok      : boolean := false;    -- son dizi dogru sirada ve surede yazildi
    signal n_writes    : natural := 0;
    signal tps1_ns, tps2_ns : natural := 0;
    signal msa_htotal, msa_vtotal, msa_hwidth, msa_vheight : natural := 0;
    signal lanes, mvid : natural := 0;
    signal good_frames : natural := 0;        -- 1024 satir x 320 kelime gelen kareler
    signal bad_frames  : natural := 0;
begin
    PRDATA_O <= (others => '0'); PREADY_O <= '1'; PSLVERR_O <= "00"; INT_O <= '0';
    AUX_TX_EN_O <= '0'; AUX_TX_IO_O <= '0'; DP_LANE_K_O <= (others => '0'); DP_LANE_DATA_O <= (others => '0');

    apb : process(PCLK_I)
        variable a, d : natural;
        variable t_tps1, t_tps2 : time := 0 ns;
        variable stage : natural := 0;   -- 0 bekle, 1 hat, 2 tps1, 3 tps2, 4 tps0, 5 scr1
        variable nw : natural := 0;
    begin
        if rising_edge(PCLK_I) then
            if PSEL_I = '1' and PENABLE_I = '1' and PWRITE_I = '1' then
                a := to_integer(unsigned(PADDR_I)); d := to_integer(unsigned(PWDATA_I(23 downto 0)));
                nw := nw + 1; n_writes <= nw;
                case a is
                    when 16#0000# =>
                        if d = 0 then stage := 0; seq_ok <= false;
                        elsif stage = 5 then seq_ok <= true; end if;
                    when 16#0008# => lanes <= d; if stage = 0 then stage := 1; end if;
                    when 16#0018# =>
                        if d = 1 and stage = 1 then stage := 2; t_tps1 := now;
                        elsif d = 2 and stage = 2 then stage := 3; t_tps2 := now; tps1_ns <= (now - t_tps1) / 1 ns;
                        elsif d = 0 and stage = 3 then stage := 4; tps2_ns <= (now - t_tps2) / 1 ns;
                        else stage := 0; end if;
                    when 16#0010# => if d = 1 and stage = 4 then stage := 5; end if;
                    when 16#00C8# => msa_htotal <= d;     -- 2.1.0 testbench sirasi
                    when 16#00CC# => msa_vtotal <= d;
                    when 16#00E8# => msa_hwidth <= d;
                    when 16#00EC# => msa_vheight <= d;
                    when others => null;
                end case;
            end if;
        end if;
    end process;

    vid : process(VCLK_I)
        variable lines, words, wl : natural := 0;
        variable inl : boolean := false;
        variable seen_vs : boolean := false;
        variable hs_n : natural := 0;
        variable hs_d : std_logic := '0';
    begin
        if rising_edge(VCLK_I) then
            mvid <= to_integer(unsigned(ASYNC_MVID_I));
            if hsync_i = '1' and hs_d = '0' then hs_n := hs_n + 1; end if;   -- 1'de aktif hsync darbeleri
            hs_d := hsync_i;
            if VSYNC_I = '1' then
                if seen_vs and lines > 0 then
                    if lines = 1024 and words = 1024 * 320 and hs_n = 1066 then good_frames <= good_frames + 1;
                    else bad_frames <= bad_frames + 1;
                        report "DP modeli: eksik kare, satir " & integer'image(lines) & ", kelime " &  integer'image(words) & ", hsync " & integer'image(hs_n) & " @ " & time'image(now);
                    end if;
                end if;
                seen_vs := true; lines := 0; words := 0; inl := false; hs_n := 0;
            elsif pixel_val_i = '1' then
                words := words + 1;
                if not inl then lines := lines + 1; inl := true; end if;
            else
                inl := false;
            end if;
        end if;
    end process;
end architecture;
