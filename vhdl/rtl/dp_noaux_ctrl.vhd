-- -----------------------------------------------------------------------------
-- dp_noaux_ctrl
-- AUX hatti OLMAYAN kart icin DisplayPort TX IP denetleyicisi (APB master).
-- Monitorle konusamadigi icin sabit bir sira uygular ("kor" link egitimi):
--   start darbesi gelince:
--   1. video kapali, hat sayisi, scrambler kapali, enhanced framing
--   2. TPS1 (saat kurtarma deseni) TPS1_US mikrosaniye
--   3. TPS2 (esitleme deseni)      TPS2_US mikrosaniye
--   4. desen kapali, MSA register'lari, scrambler acik, video acik
-- UYARI: Monitor hiz ve hat sayisini AUX'tan ogrenemedigi icin cogu monitor bu
-- yayini kabul etmez (DP standardindaki "AUX'suz egitim" opsiyoneldir).
--
-- Register adresleri (IP 2.1.0): Libero'nun urettigi DisplayPort_tb.v ve tc_videostream.txt.
--   tc_videostream.txt adresleri register numarasidir; testbench PADDR'a numara x 4 yazar
--   (paddr = {waddr[13:0], 2'd0}), yani PADDR bayt adresidir. Asagidaki adresler bayt adresi.
-- [TB]   = 2.1.0 testbench'inde var.
-- [UG22] = yalniz 2.2.0 kilavuzunda (DS50003523B) var, 2.1.0 testbench'i bu register'a yazmiyor:
--          2.1.0'da varligi DOGRULANMADI.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity dp_noaux_ctrl is
    generic (
        CLK_HZ   : natural := 50_000_000;
        LANES    : natural := 2;
        LINK_BW  : natural := 16#0A#;      -- 0x06 = 1.62 Gbps/hat (DPCLK 40.5 MHz), 0x0A = 2.7 Gbps/hat (67.5 MHz)
        -- ekran zamanlamasi (piksel): VESA 1280x1024@60, 108 MHz
        H_ACT : natural := 1280; H_FP : natural := 48; H_SYNC : natural := 112; H_BP : natural := 248;
        V_ACT : natural := 1024; V_FP : natural := 1;  V_SYNC : natural := 3;   V_BP : natural := 38;
        PCLK_KHZ : natural := 108000;
        TPS1_US  : natural := 2000;
        TPS2_US  : natural := 2000;
        SIM_DIV  : natural := 1            -- yalniz benzetim: bekleme surelerini kisaltir
    );
    port (
        clk      : in  std_logic;
        rst      : in  std_logic;
        start    : in  std_logic;          -- darbe: diziyi (yeniden) baslat
        paddr    : out std_logic_vector(15 downto 0);
        psel     : out std_logic;
        penable  : out std_logic;
        pwrite   : out std_logic;
        pwdata   : out std_logic_vector(31 downto 0);
        pready   : in  std_logic;
        video_on : out std_logic           -- dizi bitti, video yayinda
    );
end entity;

architecture rtl of dp_noaux_ctrl is
    -- IP register'lari
    constant R_VIDEO_EN  : natural := 16#0000#;  -- [TB] 0x00 video_stream_enable
    constant R_CTRL1     : natural := 16#0004#;  -- [TB] 0x01, testbench 0 yaziyor (anlami belgesiz)
    constant R_LANES     : natural := 16#0008#;  -- [TB] 0x02 hat sayisi
    constant R_LANEMASK  : natural := 16#000C#;  -- [TB] 0x03, testbench 4 hatla 0xF yaziyor (2 hat icin deger DOGRULANMADI)
    constant R_SCRAMBLER : natural := 16#0010#;  -- [TB] 0x04 scrambler_enable
    constant R_SKEW      : natural := 16#0014#;  -- [TB] 0x05 inter-lane skew enable
    constant R_TRAINING  : natural := 16#0018#;  -- [UG22] training_pattern_mode (1 = TPS1, 2 = TPS2)

    -- turetilen degerler
    constant H_TOT  : natural := H_ACT + H_FP + H_SYNC + H_BP;
    constant V_TOT  : natural := V_ACT + V_FP + V_SYNC + V_BP;
    constant DPK    : natural := LINK_BW * 27000 / 4;                -- DPCLK kHz (link hizi / 40)
    constant NVID   : natural := 32768;
    constant MVID   : natural := natural(real(NVID) * real(PCLK_KHZ) / real(4 * DPK));
    constant US     : natural := CLK_HZ / 1_000_000;

    type step_t is record
        addr    : natural;
        data    : natural;
        wait_us : natural;     -- yazmadan sonra bekleme
    end record;
    type seq_t is array (natural range <>) of step_t;
    constant SEQ : seq_t := (
        (R_VIDEO_EN,  0, 10),
        (R_CTRL1,     0, 0),
        (R_LANES,     LANES, 0),
        (R_LANEMASK,  16#F#, 0),                   -- testbench'teki deger
        (R_SCRAMBLER, 0, 0),
        (R_SKEW,      1, 0),
        (R_TRAINING,  1, TPS1_US),                 -- TPS1
        (R_TRAINING,  2, TPS2_US),                 -- TPS2
        (R_TRAINING,  0, 10),
        -- MSA: sira ve adresler 2.1.0 testbench'i (0x30..0x3B -> 0xC0..0xEC) [TB]
        (16#00C0#, MVID, 0),                       -- Mvid (asenkron modda IP ASYNC_MVID_I'yi kullanir)
        (16#00C4#, NVID, 0),                       -- Nvid (dp_mvid_meter ile ayni)
        (16#00C8#, H_TOT, 0),                      -- HTotal
        (16#00CC#, V_TOT, 0),                      -- VTotal
        (16#00D0#, H_SYNC + H_BP, 0),              -- HStart
        (16#00D4#, V_SYNC + V_BP, 0),              -- VStart
        (16#00D8#, H_SYNC, 0),                     -- HSYNC polarite (bit 15, 0 = pozitif) | genislik
        (16#00DC#, V_SYNC, 0),                     -- VSYNC polarite | genislik
        (16#00E0#, 16#20#, 0),                     -- MISC0: bit0 = 0 asenkron saat (iki ayri osilator), RGB, 8 bit
        (16#00E4#, 0, 0),                          -- MISC1
        (16#00E8#, H_ACT, 0),                      -- HWidth
        (16#00EC#, V_ACT, 0),                      -- VHeight
        (R_SCRAMBLER, 1, 0),
        (R_VIDEO_EN,  1, 0)
    );

    type st_t is (S_IDLE, S_SETUP, S_ACCESS, S_WAIT, S_DONE);
    signal st  : st_t := S_IDLE;
    signal idx : natural range 0 to SEQ'length - 1 := 0;
    signal tmr : natural := 0;
    signal von : std_logic := '0';
    signal pen_i : std_logic := '0';
begin
    penable <= pen_i;
    video_on <= von;

    process(clk) begin
        if rising_edge(clk) then
            if rst = '1' then
                st <= S_IDLE; idx <= 0; von <= '0';
                psel <= '0'; pen_i <= '0'; pwrite <= '0';
                paddr <= (others => '0'); pwdata <= (others => '0');
            else
                case st is
                    when S_IDLE | S_DONE =>
                        if start = '1' then idx <= 0; von <= '0'; st <= S_SETUP; end if;
                    when S_SETUP =>                      -- APB yazma: kurulum fazi
                        paddr  <= std_logic_vector(to_unsigned(SEQ(idx).addr, 16));
                        pwdata <= std_logic_vector(to_unsigned(SEQ(idx).data, 32));
                        pwrite <= '1'; psel <= '1'; pen_i <= '0';
                        st <= S_ACCESS;
                    when S_ACCESS =>                     -- erisim fazi, PREADY bekle
                        pen_i <= '1';
                        if pen_i = '1' and pready = '1' then
                            psel <= '0'; pen_i <= '0';
                            tmr <= SEQ(idx).wait_us * US / SIM_DIV;
                            st <= S_WAIT;
                        end if;
                    when S_WAIT =>
                        if tmr > 0 then
                            tmr <= tmr - 1;
                        elsif idx = SEQ'length - 1 then
                            von <= '1'; st <= S_DONE;
                        else
                            idx <= idx + 1; st <= S_SETUP;
                        end if;
                end case;
            end if;
        end if;
    end process;
end architecture;
