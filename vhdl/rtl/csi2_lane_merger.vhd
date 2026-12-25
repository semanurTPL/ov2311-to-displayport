-- -----------------------------------------------------------------------------
-- csi2_lane_merger (2 hat)
-- Her hattin hizali baytlarini kucuk bir FIFO'ya yazar (hatlar arasi kayma),
-- iki FIFO da veri tutunca birlikte okur: dout = hat1 & hat0 (16 bit).
-- Hat 0 = cift baytlar, hat 1 = tek baytlar. Iki hattin gecerli verisi
-- bittiginde FIFO'lar bosaltilir ve pkt_end darbesi uretilir.
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csi2_lane_merger is
    generic ( DEPTH_LOG2 : natural := 3 );
    port (
        clk        : in  std_logic;
        rst        : in  std_logic;
        l0_data    : in  std_logic_vector(7 downto 0);
        l0_valid   : in  std_logic;
        l1_data    : in  std_logic_vector(7 downto 0);
        l1_valid   : in  std_logic;
        dout       : out std_logic_vector(15 downto 0) := (others => '0');
        dout_valid : out std_logic;
        pkt_end    : out std_logic;
        overflow   : out std_logic
    );
end entity;

architecture rtl of csi2_lane_merger is
    constant D : natural := 2 ** DEPTH_LOG2;
    type mem_t is array (0 to D - 1) of std_logic_vector(7 downto 0);
    signal f0, f1      : mem_t;
    signal w0, w1, r   : unsigned(DEPTH_LOG2 downto 0) := (others => '0');
    signal any_d       : std_logic := '0';
begin
    process(clk)
        variable any, e0, e1 : std_logic;
    begin
        if rising_edge(clk) then
            any := l0_valid or l1_valid;
            if w0 = r then e0 := '1'; else e0 := '0'; end if;
            if w1 = r then e1 := '1'; else e1 := '0'; end if;
            dout_valid <= '0';
            pkt_end    <= '0';
            overflow   <= '0';
            any_d      <= any;
            if rst = '1' then
                w0 <= (others => '0'); w1 <= (others => '0'); r <= (others => '0'); any_d <= '0';
            elsif any = '0' and any_d = '1' then
                w0 <= (others => '0'); w1 <= (others => '0'); r <= (others => '0');
                pkt_end <= '1';
            else
                if l0_valid = '1' then f0(to_integer(w0(DEPTH_LOG2 - 1 downto 0))) <= l0_data; w0 <= w0 + 1; end if;
                if l1_valid = '1' then f1(to_integer(w1(DEPTH_LOG2 - 1 downto 0))) <= l1_data; w1 <= w1 + 1; end if;
                if (w0 - r) = D or (w1 - r) = D then overflow <= '1'; end if;
                if e0 = '0' and e1 = '0' then
                    dout       <= f1(to_integer(r(DEPTH_LOG2 - 1 downto 0))) & f0(to_integer(r(DEPTH_LOG2 - 1 downto 0)));
                    dout_valid <= '1';
                    r          <= r + 1;
                end if;
            end if;
        end if;
    end process;
end architecture;
