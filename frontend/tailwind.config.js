const civicBlue = {
  50: '#eef6fa', 100: '#d8edf4', 200: '#b4dbe6', 300: '#8bc7d6',
  400: '#5ca8c0', 500: '#367e9b', 600: '#215e79', 700: '#194d67',
  800: '#193f57', 900: '#15364b', 950: '#102737',
};

/** @type {import('tailwindcss').Config} */
export default {
  content: [
    "./index.html",
    "./src/**/*.{js,ts,jsx,tsx}",
  ],
  theme: {
    extend: {
      fontFamily: {
        sans: ['"Google Sans"', '"Product Sans"', '-apple-system', 'BlinkMacSystemFont', 'sans-serif'],
        mono: ['"Google Sans"', 'sans-serif'],
        display: ['"Google Sans"', 'sans-serif'],
      },
      colors: {
        blue: civicBlue,
        civic: civicBlue,
      }
    },
  },
  plugins: [],
}
