-- -----------------------------------------------------------------------------
-- sccb_init
-- OV2311'i acilista ayarlar:
--   1) sensor reset pinini birakir, PWR_MS bekler
--   2) chip ID'yi okur (0x300A/0x300B = 0x23/0x11), uyusmazsa id_error
--   3) register listesini SCCB (I2C uyumlu, 16 bit adres, 8 bit veri) ile yazar
--   4) streaming on
-- Register listesi (ov2311_init_rom) Raspberry Pi Linux surucusunden (drivers/media/i2c/ov2311.c,
-- GPL-2.0): XCLK 24 MHz, 2 hat, 400 MHz link (800 Mbps/hat), 1600x1300 RAW10,
-- HTS 0x0388 (x2), MIPI surekli saat (0x4800 = 0x00).
-- VTS bu tasarim icin 0x05C4 (1476): kamera karesi ekrandan ~12 us uzun olur,
-- cikis tarafi her karede kameraya gore hizalanir.
-- Acik-drenaj: scl_low/sda_low = '1' iken hat 0'a cekilir, '0' iken serbest.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sccb_init is
    generic (
        CLK_HZ   : natural := 100_000_000;
        SCL_HZ   : natural := 100_000;
        DEV_ADDR : std_logic_vector(6 downto 0) := "1100000";   -- 0x60 (0xC0/0xC1)
        PWR_MS   : natural := 10;
        TEST_PATTERN : boolean := false   -- true: sensor kendi test desenini gonderir (0x5E00 = 0x80);
                                          -- lens/isiktan bagimsiz MIPI yolu testi icin
    );
    port (
        clk          : in  std_logic;
        rst          : in  std_logic;
        start        : in  std_logic;     -- darbe: siralamayi baslat
        sensor_rst_n : out std_logic;     -- OV2311 XSHUTDOWN
        scl_low      : out std_logic;
        sda_low      : out std_logic;
        sda_in       : in  std_logic;
        busy         : out std_logic;
        done         : out std_logic;
        ack_error    : out std_logic;     -- yapiskan
        id_error     : out std_logic;     -- yapiskan
        chip_id      : out std_logic_vector(15 downto 0)
    );
end entity;

architecture rtl of sccb_init is
    constant QDIV : natural := CLK_HZ / (SCL_HZ * 4);
    constant MS   : natural := CLK_HZ / 1000;


    type st_t is (S_IDLE, S_PWR, S_FETCH, S_WAIT, S_OP, S_START, S_TX, S_RX, S_STOP, S_DONE);
    signal st      : st_t := S_IDLE;
    signal idx     : natural range 0 to 255 := 0;
    signal rom_w   : std_logic_vector(25 downto 0);
    signal idx_u   : unsigned(7 downto 0);
    signal step    : natural range 0 to 15 := 0;
    signal tmr     : natural range 0 to QDIV := 0;
    signal waitcnt : natural := 0;
    signal q       : natural range 0 to 3 := 0;
    signal bitn    : natural range 0 to 8 := 0;
    signal sh, rx  : std_logic_vector(7 downto 0) := (others => '0');
    signal r_type  : std_logic_vector(1 downto 0);
    signal r_addr  : std_logic_vector(15 downto 0);
    signal r_data  : std_logic_vector(7 downto 0);
    signal op      : natural range 0 to 4;     -- 0 START, 1 TX, 2 RX(NACK), 3 STOP, 4 islem sonu
    signal op_byte : std_logic_vector(7 downto 0);
    signal tick    : std_logic;
    signal scl_l, sda_l : std_logic := '0';
    signal cid     : std_logic_vector(15 downto 0) := (others => '0');
begin
    idx_u <= to_unsigned(idx, 8);
    u_rom : entity work.ov2311_init_rom port map (idx => idx_u, word => rom_w);
    r_type <= rom_w(25 downto 24);
    r_addr <= rom_w(23 downto 8);
    r_data <= rom_w(7 downto 0);
    tick   <= '1' when tmr = QDIV - 1 else '0';
    scl_low <= scl_l; sda_low <= sda_l; chip_id <= cid;

    -- islem mikro-kodu
    process(r_type, r_addr, r_data, step)
    begin
        op_byte <= x"00";
        if r_type = "00" then
            case step is
                when 0 => op <= 0;
                when 1 => op <= 1; op_byte <= DEV_ADDR & '0';
                when 2 => op <= 1; op_byte <= r_addr(15 downto 8);
                when 3 => op <= 1; op_byte <= r_addr(7 downto 0);
                when 4 =>
                    op <= 1; op_byte <= r_data;
                    if TEST_PATTERN and r_addr = x"5E00" then op_byte <= x"80"; end if;
                when 5 => op <= 3;
                when others => op <= 4;
            end case;
        else
            case step is
                when 0 => op <= 0;
                when 1 => op <= 1; op_byte <= DEV_ADDR & '0';
                when 2 => op <= 1; op_byte <= r_addr(15 downto 8);
                when 3 => op <= 1; op_byte <= r_addr(7 downto 0);
                when 4 => op <= 3;
                when 5 => op <= 0;
                when 6 => op <= 1; op_byte <= DEV_ADDR & '1';
                when 7 => op <= 2;
                when 8 => op <= 3;
                when others => op <= 4;
            end case;
        end if;
    end process;

    process(clk)
    begin
        if rising_edge(clk) then
            if rst = '1' then
                st <= S_IDLE; tmr <= 0; q <= 0; idx <= 0; step <= 0;
                scl_l <= '0'; sda_l <= '0'; sensor_rst_n <= '0';
                busy <= '0'; done <= '0'; ack_error <= '0'; id_error <= '0'; cid <= (others => '0');
            else
                if tick = '1' then tmr <= 0; else tmr <= tmr + 1; end if;
                case st is
                    when S_IDLE =>
                        if start = '1' then
                            busy <= '1'; done <= '0'; idx <= 0;
                            sensor_rst_n <= '1'; waitcnt <= PWR_MS * MS; st <= S_PWR;
                        end if;
                    when S_PWR =>
                        if waitcnt = 0 then st <= S_FETCH; else waitcnt <= waitcnt - 1; end if;
                    when S_FETCH =>
                        step <= 0;
                        case r_type is
                            when "11"   => st <= S_DONE;
                            when "01"   => waitcnt <= to_integer(unsigned(r_data)) * MS; st <= S_WAIT;
                            when others => st <= S_OP;
                        end case;
                    when S_WAIT =>
                        if waitcnt = 0 then idx <= idx + 1; st <= S_FETCH; else waitcnt <= waitcnt - 1; end if;
                    when S_OP =>
                        q <= 0; tmr <= 0; bitn <= 0; sh <= op_byte;
                        case op is
                            when 0 => st <= S_START;
                            when 1 => st <= S_TX;
                            when 2 => st <= S_RX;
                            when 3 => st <= S_STOP;
                            when others =>
                                if r_type = "10" then
                                    if rx /= r_data then id_error <= '1'; end if;
                                    if r_addr(0) = '0' then cid(15 downto 8) <= rx; else cid(7 downto 0) <= rx; end if;
                                end if;
                                idx <= idx + 1; st <= S_FETCH;
                        end case;
                    -- START: SDA serbest -> SCL=1 -> SDA=0 -> SCL=0 (tekrarli START'i da kapsar)
                    when S_START =>
                        if tick = '1' then
                            case q is
                                when 0 => sda_l <= '0';
                                when 1 => scl_l <= '0';
                                when 2 => sda_l <= '1';
                                when 3 => scl_l <= '1'; step <= step + 1; st <= S_OP;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    -- TX: 8 veri biti + slave ACK
                    when S_TX =>
                        if tick = '1' then
                            case q is
                                when 0 => if bitn = 8 then sda_l <= '0'; else sda_l <= not sh(7); end if;
                                when 1 => scl_l <= '0';
                                when 2 => if bitn = 8 and sda_in = '1' then ack_error <= '1'; end if;
                                when 3 =>
                                    scl_l <= '1';
                                    if bitn = 8 then step <= step + 1; st <= S_OP;
                                    else bitn <= bitn + 1; sh <= sh(6 downto 0) & '0'; end if;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    -- RX: 8 veri biti oku + master NACK
                    when S_RX =>
                        if tick = '1' then
                            case q is
                                when 0 => sda_l <= '0';
                                when 1 => scl_l <= '0';
                                when 2 => if bitn /= 8 then rx <= rx(6 downto 0) & sda_in; end if;
                                when 3 =>
                                    scl_l <= '1';
                                    if bitn = 8 then step <= step + 1; st <= S_OP; else bitn <= bitn + 1; end if;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    -- STOP: SDA=0 -> SCL=1 -> SDA=1
                    when S_STOP =>
                        if tick = '1' then
                            case q is
                                when 0 => sda_l <= '1';
                                when 1 => scl_l <= '0';
                                when 2 => sda_l <= '0';
                                when 3 => step <= step + 1; st <= S_OP;
                            end case;
                            q <= (q + 1) mod 4;
                        end if;
                    when S_DONE =>
                        busy <= '0'; done <= '1';
                end case;
            end if;
        end if;
    end process;
end architecture;
