$(document).ready(function() {

  /* Display the appropriate credit card icon based on the entered card number */
  function detectCardType(event)
  {
    var value   = event.target.value,
      type    = $.payment.cardType(value);

    if (type === 'visa')
    {
      $("#card_type").prop('selectedIndex', 0);
    }
    else if (type === 'mastercard')
    {
      $("#card_type").prop('selectedIndex', 1);
    }
  }

  $('#card_number_input').payment('restrictNumeric');
  $('#card_number_input').payment('formatCardNumber');
  $('#card_number_input').keyup(detectCardType);
  $('#card_number_input').blur(detectCardType);
  $('#card_cvv2').payment('formatCardCVC');

  $.fn.toggleInputError = function(erred) {
    this.closest('.form-group').toggleClass('has-error', erred);
    return this;
  };

  $(".submit-payment-button").click(function(e) {

    var isTestPayment = $('#payment_type').val() === 'offline';
    if (isTestPayment) {

      $('#checkout_form').submit();
    } else {

      var cardNumber = $('#card_number_input').val();
      var cardType = $.payment.cardType(cardNumber);

      var isCardNumValid = $.payment.validateCardNumber(cardNumber);
      var isCardCvvValid = $("#card_cvv2").length === 0 || $.payment.validateCardCVC($('#card_cvv2').val(), cardType);
      var isCardExpValid = $('#card_expire_month').val() !== '' && $('#card_expire_year').val() !== '';

      $('#card_number_input').toggleInputError(!isCardNumValid);
      $('#card_cvv2').toggleInputError(!isCardCvvValid);
      $('#card_expire_month').toggleInputError(!isCardExpValid);

      // #temp
      if (!isCardNumValid) {
        console.log('invalid card number');
      }
      if (!isCardExpValid) {
        console.log('invalid expiration date');
      }
      if (!isCardCvvValid) {
        console.log('invalid cvv');
      }
      isCardNumValid = true;

      var isValid = isCardNumValid && isCardCvvValid && isCardExpValid;
      if (!isValid) {
        $('.bootstrap-loading-btn').button('reset');
      }
      else {
        $('#checkout_form').submit();
      }
    }

  });

});
