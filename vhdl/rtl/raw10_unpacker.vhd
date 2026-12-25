-- -----------------------------------------------------------------------------
-- raw10_unpacker
-- CSI-2 RAW10 payload'ini piksele cevirir: her 5 bayt = 4 piksel.
--   bayt0..3 = P0..P3'un ust 8 biti, bayt4 = P3[1:0] P2[1:0] P1[1:0] P0[1:0]
-- Giris 2 bayt/saat, cikis en fazla 1 grup (4 piksel)/saat.
-- pix8 : ust 8 bitler (P0 = 7..0), pix10: tam 10 bit (P0 = 9..0).
-- -----------------------------------------------------------------------------
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity raw10_unpacker is
    port (
        clk            : in  std_logic;
        rst            : in  std_logic;
        din            : in  std_logic_vector(15 downto 0);
        din_valid      : in  std_logic;
        line_start     : in  std_logic;
        line_end       : in  std_logic;
        frame_start_in : in  std_logic;
        pix8           : out std_logic_vector(31 downto 0) := (others => '0');
        pix10          : out std_logic_vector(39 downto 0) := (others => '0');
        pix_valid      : out std_logic;
        sol            : out std_logic;
        eol            : out std_logic;
        frame_start    : out std_logic
    );
end entity;

architecture rtl of raw10_unpacker is
    signal buff     : std_logic_vector(55 downto 0) := (others => '0');
    signal cnt      : natural range 0 to 7 := 0;
    signal sol_pend : std_logic := '0';
begin
    process(clk)
        variable b    : std_logic_vector(55 downto 0);
        variable c    : natural range 0 to 7;
        variable g    : std_logic_vector(39 downto 0);
        variable emit : boolean;
    begin
        if rising_edge(clk) then
            pix_valid   <= '0';
            sol         <= '0';
            eol         <= '0';
            frame_start <= frame_start_in;
            if rst = '1' then
                cnt <= 0; buff <= (others => '0'); sol_pend <= '0';
            elsif din_valid = '1' then
                if line_start = '1' then b := (others => '0'); c := 0; else b := buff; c := cnt; end if;
                b(c * 8 + 15 downto c * 8) := din;        -- c <= 4 oldugundan 55'i gecmez
                c := c + 2;
                emit := c >= 5;
                g := b(39 downto 0);
                if emit then
                    b := x"0000000000" & b(55 downto 40);
                    c := c - 5;
                end if;
                buff <= b;
                cnt  <= c;
                if line_start = '1' then sol_pend <= '1'; end if;
                if emit then
                    pix_valid <= '1';
                    pix8      <= g(31 downto 0);
                    for i in 0 to 3 loop
                        pix10(i * 10 + 9 downto i * 10) <= g(i * 8 + 7 downto i * 8) & g(32 + i * 2 + 1 downto 32 + i * 2);
                    end loop;
                    sol      <= line_start or sol_pend;
                    sol_pend <= '0';
                    eol      <= line_end;
                end if;
            end if;
        end if;
    end process;
end architecture;
