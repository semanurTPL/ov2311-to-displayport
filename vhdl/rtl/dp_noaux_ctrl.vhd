-- -----------------------------------------------------------------------------
-- dp_noaux_ctrl
-- AUX hatti OLMAYAN kart icin DisplayPort TX IP denetleyicisi (APB master).
-- Monitorle konusamadigi icin sabit bir sira uygular ("kor" link egitimi):
--   start darbesi gelince (FSM: STATE_IDLE -> [STATE_APB_SETUP -> STATE_APB_ACCESS ->
--   STATE_WAIT_AFTER_WRITE] her satir icin -> STATE_VIDEO_ON):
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
        H_ACTIVE : natural := 1280; H_FRONT_PORCH : natural := 48; H_SYNC : natural := 112; H_BACK_PORCH : natural := 248;
        V_ACTIVE : natural := 1024; V_FRONT_PORCH : natural := 1;  V_SYNC : natural := 3;   V_BACK_PORCH : natural := 38;
        PIXEL_CLOCK_KHZ : natural := 108000;
        TPS1_US  : natural := 2000;
        TPS2_US  : natural := 2000;
        SIM_DIV  : natural := 1            -- yalniz benzetim: bekleme surelerini kisaltir
    );
    port (
        clk            : in  std_logic;
        reset          : in  std_logic;
        start          : in  std_logic;          -- darbe: diziyi (yeniden) baslat
        apb_address    : out std_logic_vector(15 downto 0);
        apb_select     : out std_logic;
        apb_enable     : out std_logic;
        apb_write      : out std_logic;
        apb_write_data : out std_logic_vector(31 downto 0);
        apb_ready      : in  std_logic;
        video_on       : out std_logic           -- dizi bitti, video yayinda
    );
end entity;

architecture rtl of dp_noaux_ctrl is
    -- IP register'lari (bayt adresi)
    constant REGISTER_VIDEO_STREAM_ENABLE : natural := 16#0000#;  -- [TB] 0x00
    constant REGISTER_CONTROL_1           : natural := 16#0004#;  -- [TB] 0x01, testbench 0 yaziyor (anlami belgesiz)
    constant REGISTER_LANE_COUNT          : natural := 16#0008#;  -- [TB] 0x02 hat sayisi
    constant REGISTER_LANE_MASK           : natural := 16#000C#;  -- [TB] 0x03, testbench 4 hatla 0xF yaziyor (2 hat icin deger DOGRULANMADI)
    constant REGISTER_SCRAMBLER_ENABLE    : natural := 16#0010#;  -- [TB] 0x04
    constant REGISTER_INTER_LANE_SKEW     : natural := 16#0014#;  -- [TB] 0x05
    constant REGISTER_TRAINING_PATTERN    : natural := 16#0018#;  -- [UG22] 1 = TPS1, 2 = TPS2, 0 = kapali
    -- MSA register'lari: sira ve adresler 2.1.0 testbench'i (0x30..0x3B -> 0xC0..0xEC) [TB]
    constant REGISTER_MSA_MVID            : natural := 16#00C0#;
    constant REGISTER_MSA_NVID            : natural := 16#00C4#;
    constant REGISTER_MSA_HTOTAL          : natural := 16#00C8#;
    constant REGISTER_MSA_VTOTAL          : natural := 16#00CC#;
    constant REGISTER_MSA_HSTART          : natural := 16#00D0#;
    constant REGISTER_MSA_VSTART          : natural := 16#00D4#;
    constant REGISTER_MSA_HSYNC_WIDTH     : natural := 16#00D8#;   -- bit 15 polarite (0 = pozitif) | genislik
    constant REGISTER_MSA_VSYNC_WIDTH     : natural := 16#00DC#;
    constant REGISTER_MSA_MISC0           : natural := 16#00E0#;
    constant REGISTER_MSA_MISC1           : natural := 16#00E4#;
    constant REGISTER_MSA_HWIDTH          : natural := 16#00E8#;
    constant REGISTER_MSA_VHEIGHT         : natural := 16#00EC#;

    -- turetilen degerler
    constant H_TOTAL   : natural := H_ACTIVE + H_FRONT_PORCH + H_SYNC + H_BACK_PORCH;
    constant V_TOTAL   : natural := V_ACTIVE + V_FRONT_PORCH + V_SYNC + V_BACK_PORCH;
    constant LINK_CLOCK_KHZ : natural := LINK_BW * 27000 / 4;              -- DPCLK kHz (hat hizi / 40)
    constant NVID      : natural := 32768;
    constant MVID      : natural := natural(real(NVID) * real(PIXEL_CLOCK_KHZ) / real(4 * LINK_CLOCK_KHZ));
    constant MISC0_ASYNC_RGB_8BIT : natural := 16#20#;  -- bit0 = 0 asenkron saat (iki ayri osilator), RGB, 8 bit
    constant CLOCKS_PER_US : natural := CLK_HZ / 1_000_000;

    type write_step_type is record
        address : natural;
        data    : natural;
        wait_us : natural;     -- yazmadan sonra bekleme
    end record;
    type write_sequence_type is array (natural range <>) of write_step_type;
    constant WRITE_SEQUENCE : write_sequence_type := (
        (REGISTER_VIDEO_STREAM_ENABLE, 0, 10),
        (REGISTER_CONTROL_1,           0, 0),
        (REGISTER_LANE_COUNT,          LANES, 0),
        (REGISTER_LANE_MASK,           16#F#, 0),          -- testbench'teki deger
        (REGISTER_SCRAMBLER_ENABLE,    0, 0),
        (REGISTER_INTER_LANE_SKEW,     1, 0),
        (REGISTER_TRAINING_PATTERN,    1, TPS1_US),        -- TPS1 (saat kurtarma)
        (REGISTER_TRAINING_PATTERN,    2, TPS2_US),        -- TPS2 (esitleme)
        (REGISTER_TRAINING_PATTERN,    0, 10),
        (REGISTER_MSA_MVID,            MVID, 0),           -- asenkron modda IP ASYNC_MVID_I'yi kullanir
        (REGISTER_MSA_NVID,            NVID, 0),           -- dp_mvid_meter ile ayni
        (REGISTER_MSA_HTOTAL,          H_TOTAL, 0),
        (REGISTER_MSA_VTOTAL,          V_TOTAL, 0),
        (REGISTER_MSA_HSTART,          H_SYNC + H_BACK_PORCH, 0),
        (REGISTER_MSA_VSTART,          V_SYNC + V_BACK_PORCH, 0),
        (REGISTER_MSA_HSYNC_WIDTH,     H_SYNC, 0),
        (REGISTER_MSA_VSYNC_WIDTH,     V_SYNC, 0),
        (REGISTER_MSA_MISC0,           MISC0_ASYNC_RGB_8BIT, 0),
        (REGISTER_MSA_MISC1,           0, 0),
        (REGISTER_MSA_HWIDTH,          H_ACTIVE, 0),
        (REGISTER_MSA_VHEIGHT,         V_ACTIVE, 0),
        (REGISTER_SCRAMBLER_ENABLE,    1, 0),
        (REGISTER_VIDEO_STREAM_ENABLE, 1, 0)
    );

    type state_type is (STATE_IDLE, STATE_APB_SETUP, STATE_APB_ACCESS, STATE_WAIT_AFTER_WRITE, STATE_VIDEO_ON);
    signal state             : state_type := STATE_IDLE;
    signal step_index        : natural range 0 to WRITE_SEQUENCE'length - 1 := 0;
    signal wait_counter      : natural := 0;
    signal video_on_register : std_logic := '0';
    signal apb_enable_register : std_logic := '0';
begin
    apb_enable <= apb_enable_register;
    video_on   <= video_on_register;

    process(clk)
    begin
        if rising_edge(clk) then
            if reset = '1' then
                state               <= STATE_IDLE;
                step_index          <= 0;
                video_on_register   <= '0';
                apb_select          <= '0';
                apb_enable_register <= '0';
                apb_write           <= '0';
                apb_address         <= (others => '0');
                apb_write_data      <= (others => '0');
            else
                case state is
                    when STATE_IDLE | STATE_VIDEO_ON =>
                        if start = '1' then
                            step_index        <= 0;
                            video_on_register <= '0';
                            state             <= STATE_APB_SETUP;
                        end if;

                    when STATE_APB_SETUP =>              -- APB yazma: kurulum fazi
                        apb_address         <= std_logic_vector(to_unsigned(WRITE_SEQUENCE(step_index).address, 16));
                        apb_write_data      <= std_logic_vector(to_unsigned(WRITE_SEQUENCE(step_index).data, 32));
                        apb_write           <= '1';
                        apb_select          <= '1';
                        apb_enable_register <= '0';
                        state               <= STATE_APB_ACCESS;

                    when STATE_APB_ACCESS =>             -- erisim fazi, PREADY bekle
                        apb_enable_register <= '1';
                        if apb_enable_register = '1' and apb_ready = '1' then
                            apb_select          <= '0';
                            apb_enable_register <= '0';
                            wait_counter        <= WRITE_SEQUENCE(step_index).wait_us * CLOCKS_PER_US / SIM_DIV;
                            state               <= STATE_WAIT_AFTER_WRITE;
                        end if;

                    when STATE_WAIT_AFTER_WRITE =>
                        if wait_counter > 0 then
                            wait_counter <= wait_counter - 1;
                        elsif step_index = WRITE_SEQUENCE'length - 1 then
                            video_on_register <= '1';
                            state             <= STATE_VIDEO_ON;
                        else
                            step_index <= step_index + 1;
                            state      <= STATE_APB_SETUP;
                        end if;
                end case;
            end if;
        end if;
    end process;
end architecture;
