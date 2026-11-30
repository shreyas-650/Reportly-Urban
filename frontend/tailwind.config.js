const interfaceFont = [
  '"Segoe UI Variable Text"', 'Inter', '"Segoe UI"', 'system-ui', 'sans-serif',
];

const harborBlue = {
  50: '#edf6f8',
  100: '#d7ebef',
  200: '#b1d8e1',
  300: '#84bdcc',
  400: '#4d9aad',
  500: '#297e93',
  600: '#17647a',
  700: '#104f63',
  800: '#123f50',
  900: '#123342',
  950: '#0b222d',
};

/** @type {import('tailwindcss').Config} */
export default {
  content: [
    './index.html',
    './src/**/*.{js,ts,jsx,tsx}',
  ],
  theme: {
    extend: {
      fontFamily: {
        sans: interfaceFont,
        display: interfaceFont,
      },
      colors: {
        blue: harborBlue,
        civic: harborBlue,
        slate: {
          50: '#f5f7f8',
          100: '#eaf0f2',
          200: '#d7e1e5',
          300: '#b7c6ce',
          400: '#81939f',
          500: '#5b6f7d',
          600: '#435967',
          700: '#344a58',
          800: '#243a48',
          900: '#172e3d',
          950: '#0f212c',
        },
      },
      borderRadius: {
        xl: '0.625rem',
        '2xl': '0.875rem',
        '3xl': '1.125rem',
      },
    },
  },
  plugins: [
    function interfaceTypography({ addBase }) {
      addBase({
        'body.font-sans :where(button, input, select, textarea)': { fontFamily: 'inherit' },
        'h1, h2': { textWrap: 'balance' },
      });
    },
  ],
}
